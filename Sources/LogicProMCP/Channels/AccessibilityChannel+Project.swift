import ApplicationServices
import AppKit
import Foundation

/// Project/document surface: project info, Save As via AX dialog, and marker reads.
extension AccessibilityChannel {
    // MARK: - Creator Studio New Project chooser

    static func blankApplicationCanRevealChooser(windowCount: Int?) -> Bool {
        windowCount == 0
    }

    /// How many of Logic's windows are DOCUMENTS, which is what the open-document precondition is
    /// really asking about (#590).
    ///
    /// A freshly launched Logic shows "Choose a Project". Counting raw windows made that chooser an
    /// open document, so `project.new` refused from the exact state Logic lands in at launch — the
    /// state every first-time caller is in, needing no unusual configuration at all. The classifier
    /// this needs already existed and is already used by `getTrackHeaders` for the same reason.
    ///
    /// The precondition's own reasoning is untouched and still sound: with a real document open, a
    /// newly created project's window cannot be told apart from the ones already on screen. A
    /// chooser does not create that ambiguity — it is titled, it is not a project, and driving
    /// File > New with it still on screen was measured to create the project anyway.
    static func documentWindowCount(
        _ windows: [AXUIElement]?,
        runtime: AXLogicProElements.Runtime
    ) -> Int? {
        guard let windows else { return nil }
        return windows.filter { !isPositivelyTheProjectChooser($0, runtime: runtime) }.count
    }

    /// A window is excluded from the document count only when BOTH signals say chooser.
    ///
    /// The title alone is not safe in the direction that matters. `isProjectPickerWindow` matches
    /// the title by CONTAINMENT, so a real project the user named "Choose a Project" produces the
    /// arrange window "Choose a Project - Tracks" and would stop being counted — and then
    /// `project.new` would proceed with a genuine document open, which is the ambiguity the
    /// precondition exists to prevent. The old defect refused too often; a fix that accepts too
    /// often is worse.
    ///
    /// So the title is paired with a structural signal. Measured on Logic Pro 12.3:
    ///
    ///     [Untitled 56 - Tracks]  AXDocument = file:///…/Untitled%2056.logicx/
    ///     [Choose a Project]      AXDocument = missing value
    ///
    /// A document window carries `AXDocument`; the chooser does not. Every uncertain case falls to
    /// "this is a document": an unreadable title, an unreadable `AXDocument`, or a title that does
    /// not match all count as documents, so a failure to identify the chooser costs a refusal rather
    /// than an ambiguous creation.
    static func isPositivelyTheProjectChooser(
        _ window: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard AXLogicProElements.isProjectPickerWindow(window, runtime: runtime) else { return false }
        if case .success(nil) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) {
            return true
        }
        return false
    }

    /// Positively identify Logic's project-chooser shell without granting any
    /// mutation authority. `false` means only "not positively observed"; an
    /// unreadable or malformed AX/CG value is never evidence that the chooser
    /// is absent.
    ///
    /// This is intentionally separate from `isPositivelyTheProjectChooser`
    /// and `exactEmptyProjectChooserIsVisible`. Those helpers protect the
    /// existing document-count and mutation protocols and retain their exact
    /// semantics. Readiness needs a narrower shell observation: one exact
    /// localized title, no AXDocument, and no competing document window.
    static func projectChooserShellIsPositivelyObserved(
        runtime: AXLogicProElements.Runtime = .production
    ) -> Bool {
        guard let logicPID = runtime.logicProPID() else { return false }
        let app = AXHelpers.axApp(pid: logicPID, runtime: runtime.ax)
        guard let windows = projectChooserAXWindowsRead(app, runtime: runtime.ax) else {
            return false
        }
        guard windows.count <= 1,
              let mainWindow = projectChooserMainWindowRead(app, runtime: runtime.ax) else {
            return false
        }

        switch windows.count {
        case 1:
            let window = windows[0]
            guard projectChooserMainWindow(mainWindow, permits: window),
                  exactChooserTitleRead(window, runtime: runtime.ax),
                  case .success(nil) = AXLogicProElements.projectPickerDocumentRead(
                    window,
                    runtime: runtime
                  ) else {
                return false
            }
            return true

        case 0:
            guard case .absent = mainWindow else { return false }
            return cgProjectChooserShellIsPositivelyObserved(
                logicPID: logicPID,
                windows: runtime.onScreenWindowList()
            )

        default:
            return false
        }
    }

    /// Require a status-preserving reader even on injected runtimes.
    private static func projectChooserAXWindowsRead(
        _ app: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement]? {
        guard runtime.attributeValueResult != nil,
              case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                app, kAXWindowsAttribute as String, runtime: runtime) else { return nil }
        return windows
    }

    private enum ProjectChooserMainWindowRead {
        case absent
        case window(AXUIElement)
    }

    private static func projectChooserMainWindowRead(
        _ app: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> ProjectChooserMainWindowRead? {
        guard let attributeValueResult = runtime.attributeValueResult else { return nil }
        switch attributeValueResult(app, kAXMainWindowAttribute as String) {
        case .success(nil):
            return .absent
        case .success(let value?):
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return .window(unsafeBitCast(value, to: AXUIElement.self))
        case .failure:
            return nil
        }
    }

    private static func projectChooserMainWindow(
        _ observed: ProjectChooserMainWindowRead,
        permits chooser: AXUIElement
    ) -> Bool {
        switch observed {
        case .absent:
            return true
        case .window(let mainWindow):
            return CFEqual(mainWindow, chooser)
        }
    }

    private static func exactChooserTitleRead(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        let titleRead: Result<AnyObject?, AXHelpers.AXStatusError> =
            AXHelpers.getAttributeResult(
                window,
                kAXTitleAttribute as String,
                runtime: runtime
            )
        guard case let .success(value?) = titleRead,
              CFGetTypeID(value) == CFStringGetTypeID(),
              let title = value as? String else {
            return false
        }
        return isExactProjectChooserWindowTitle(title)
    }

    private static func cgProjectChooserShellIsPositivelyObserved(
        logicPID: pid_t,
        windows: [[String: Any]]?
    ) -> Bool {
        guard let windows else { return false }
        var normalWindows: [(title: String, bounds: CGRect)] = []

        for row in windows {
            guard let ownerValue = projectChooserExactIntegral(
                    row[kCGWindowOwnerPID as String]
                  ),
                  ownerValue > 0,
                  let owner = pid_t(exactly: ownerValue) else {
                return false
            }
            guard owner == logicPID else { continue }
            guard let layerValue = projectChooserExactIntegral(row[kCGWindowLayer as String]),
                  let layer = Int32(exactly: layerValue) else { return false }
            if Int(layer) == LogicOnScreenWindows.popupMenuLevel {
                continue
            }
            guard layer == 0 else { continue }

            guard let numberValue = projectChooserExactIntegral(row[kCGWindowNumber as String]),
                  let windowNumber = UInt32(exactly: numberValue),
                  windowNumber > kCGNullWindowID,
                  let boundsDictionary = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(
                    dictionaryRepresentation: boundsDictionary as CFDictionary
                  ),
                  bounds.origin.x.isFinite,
                  bounds.origin.y.isFinite,
                  bounds.width.isFinite,
                  bounds.height.isFinite,
                  bounds.width > 0,
                  bounds.height > 0,
                  let title = row[kCGWindowName as String] as? String,
                  !title.isEmpty else {
                return false
            }
            normalWindows.append((title, bounds))
        }

        guard normalWindows.count == 1 else { return false }
        return isExactProjectChooserWindowTitle(normalWindows[0].title)
    }

    private static func projectChooserExactIntegral(_ value: Any?) -> Int64? {
        guard let numberObject = value as? NSNumber,
              CFGetTypeID(numberObject) == CFNumberGetTypeID(),
              CFGetTypeID(numberObject) != CFBooleanGetTypeID() else {
            return nil
        }
        let number = unsafeBitCast(numberObject, to: CFNumber.self)
        guard !CFNumberIsFloatType(number) else { return nil }
        var integral: Int64 = 0
        guard CFNumberGetValue(number, .sInt64Type, &integral),
              NSNumber(value: integral).compare(numberObject) == .orderedSame else {
            return nil
        }
        return integral
    }

    static func createEmptyProjectFromQualifiedState(
        runtime: AXLogicProElements.Runtime = .production
    ) async -> ChannelResult {
        if exactEmptyProjectChooserIsVisible(runtime: runtime) {
            return await createEmptyProjectFromChooser(runtime: runtime)
        }

        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .error(HonestContract.encodeStateC(
                error: .logicNotRunning,
                hint: "Logic Pro's accessibility root is unavailable, so no project could be created.",
                extras: ["operation": "project.new", "write_attempted": false]
            ))
        }
        let windows: [AXUIElement]? = AXHelpers.getAttribute(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        )
        let documentWindows = documentWindowCount(windows, runtime: runtime)
        guard blankApplicationCanRevealChooser(windowCount: documentWindows) else {
            // A DESIGNED precondition, not a failure to try: with a document already open, a second
            // project's window cannot be told apart from the ones already on screen, so this route
            // refuses rather than certify an ambiguous creation
            // (`Issue516DirectProjectCreationTests.onlyFromZeroWindows`).
            //
            // What it used to say was "Creator Studio has a non-chooser window" — a claim about a
            // product the operator is probably not running (measured on desktop Logic Pro 12.3,
            // 2026-08-17), delivered as bare prose that the router could not recognise as a State C
            // envelope and therefore relabelled `channels_exhausted`. That code means "every channel
            // in the chain reported itself unavailable"; here the one channel ran and declined on
            // purpose. Two false statements about the caller's situation, in one refusal.
            let count = documentWindows
            var extras: [String: Any] = [
                "operation": "project.new",
                "write_attempted": false,
                "safe_to_retry": false,
                "failure_stage": "precondition_open_document",
                "automatic_precondition_attempts_exhausted": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                // Both numbers, so a reader can see that a chooser on screen was NOT the reason
                // (#590). When they differ, the difference is chooser windows.
                "observed_all_window_count": windows?.count ?? NSNull(),
            ]
            if let count { extras["observed_window_count"] = count }
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState,
                hint: count.map {
                    "project.new requires Logic to have no open document; \($0) window(s) are open. "
                        + "With a document already open a newly created project cannot be told apart "
                        + "from the windows already on screen, so nothing was attempted."
                } ?? "project.new could not read Logic's window list, so it cannot establish that no "
                    + "document is open; nothing was attempted.",
                extras: extras
            ))
        }

        // Drive the menu through AX with locale-resolved titles instead of an AppleScript that
        // names the English menu. Measured on a Korean Logic: the bar item is `파일` and the entry is
        // `신규`, so the previous script returned EXACT_NEW_NOT_FOUND and project.new failed in 2.8 s
        // without ever reaching either creation branch (#519). This also drops the System Events
        // dependency, which needs its own Automation grant and raises a prompt this process cannot
        // dismiss.
        guard let menuBarAny = AXHelpers.getAttribute(app, "AXMenuBar", runtime: runtime.ax) as AXUIElement?,
              let fileItem = AXLocalePolicy.findMenuBarItem(
                  in: menuBarAny, matching: AXLocalePolicy.fileMenuBar, runtime: runtime.ax
              )
        else {
            // A locale gap is a missing target, not an exhausted channel chain. As bare prose these
            // two were relabelled `channels_exhausted`, which tells the operator to look at channel
            // health when what is actually missing is a measured label for their language.
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "The File menu could not be resolved in this Logic's language. Measured names: "
                    + AXLocalePolicy.fileMenuBar.labels.joined(separator: ", ") + ".",
                extras: [
                    "operation": "project.new",
                    "write_attempted": false,
                    "failure_stage": "file_menu_resolution",
                    "known_labels": AXLocalePolicy.fileMenuBar.labels,
                ]
            ))
        }
        guard let newItem = AXLocalePolicy.findMenuItem(
            under: fileItem, matching: AXLocalePolicy.newProjectMenuItem, runtime: runtime.ax
        ) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "The New entry under the File menu could not be resolved in this Logic's "
                    + "language. Measured names: "
                    + AXLocalePolicy.newProjectMenuItem.labels.joined(separator: ", ") + ".",
                extras: [
                    "operation": "project.new",
                    "write_attempted": false,
                    "failure_stage": "new_menu_item_resolution",
                    "known_labels": AXLocalePolicy.newProjectMenuItem.labels,
                ]
            ))
        }
        // Press the bar item first so the menu materialises, then the entry. The return codes are
        // not consulted: on Logic 12.3 a press that works can still report failure, so the observed
        // window below is the only thing that decides.
        let alreadyOpen = menuIsShown(of: fileItem, runtime: runtime)
        if !alreadyOpen {
            _ = AXHelpers.performAction(fileItem, kAXPressAction as String, runtime: runtime.ax)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard !Task.isCancelled, OperationTraceContext.admitMenuChoice() else {
            var facts: [String: Any] = ["operation": "project.new", "write_attempted": false]
            if !alreadyOpen { facts["menu_closed"] = await closeMenu(of: fileItem, runtime: runtime) }
            return .error(HonestContract.encodeStateC(error: OperationTraceContext.menuChoiceError,
                hint: "Stopped before picking New.", extras: facts))
        }
        _ = AXHelpers.performAction(newItem, kAXPickAction as String, runtime: runtime.ax)

        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if exactEmptyProjectChooserIsVisible(runtime: runtime) {
                return await createEmptyProjectFromChooser(runtime: runtime, openedHere: true)
            }
            // Logic does not always answer File > New with the chooser. Where the chooser is skipped
            // it creates the untitled project immediately and presents only the mandatory New Track
            // sheet — measured live: the arrange window read "Untitled 56 - Tracks" while this loop
            // was still waiting for a chooser that was never coming, and the operation then reported
            // failure for a project it had just created. A created project IS the requested outcome,
            // so accept it here rather than timing out beside it.
            if exactCreatedProjectWindow(runtime: runtime) != nil {
                return await observeProjectCreationOutcome(runtime: runtime, selection: "direct")
            }
        }
        return .error(
            "Exact File > New exposed neither Logic's project chooser nor a created project window"
        )
    }

    static func exactEmptyProjectChooserIsVisible(
        runtime: AXLogicProElements.Runtime = .production
    ) -> Bool {
        exactEmptyProjectChooserWindow(runtime: runtime) != nil
    }

    private static func exactEmptyProjectChooserWindow(
        runtime: AXLogicProElements.Runtime
    ) -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        let enumerated: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) ?? []
        let candidates: [AXUIElement]
        if enumerated.isEmpty,
           let main: AXUIElement = AXHelpers.getAttribute(
               app, kAXMainWindowAttribute as String, runtime: runtime.ax
           ) {
            candidates = [main]
        } else {
            // The Creator Studio chooser can be exposed as a dialog. The
            // generic mainWindow helper intentionally excludes dialogs to
            // protect arrange reads, so this chooser-only classifier must
            // inspect every AX window and still require one exact match.
            candidates = enumerated
        }
        let matches = candidates.filter { window in
            let windowTitle = AXHelpers.getTitle(window, runtime: runtime.ax)
            guard isExactProjectChooserWindowTitle(windowTitle) else { return false }
            let emptyProjectLabels = AXHelpers.findAllDescendants(
                of: window, role: kAXStaticTextRole as String, maxDepth: 12, outsideContentTables: true, runtime: runtime.ax
            ).filter {
                let value = AXHelpers.getValue($0, runtime: runtime.ax) as? String
                return isExactEmptyProjectLabel(
                    title: AXHelpers.getTitle($0, runtime: runtime.ax), value: value
                )
            }
            let chooseButtons = AXHelpers.findAllDescendants(
                of: window, role: kAXButtonRole as String, maxDepth: 12, outsideContentTables: true, runtime: runtime.ax
            ).filter { AXLocalePolicy.projectChooserCommitButton.matches(AXHelpers.getTitle($0, runtime: runtime.ax), mode: .exactStrict) }
            let chooseEnabled: Bool = chooseButtons.first.flatMap {
                AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
            } ?? false
            return chooserSelectionIsUnambiguous(
                windowTitle: windowTitle,
                emptyProjectLabelCount: emptyProjectLabels.count,
                chooseButtonCount: chooseButtons.count,
                chooseEnabled: chooseEnabled
            )
        }
        return matches.count == 1 ? matches[0] : nil
    }

    static func chooserSelectionIsUnambiguous(
        windowTitle: String?,
        emptyProjectLabelCount: Int,
        chooseButtonCount: Int,
        chooseEnabled: Bool
    ) -> Bool {
        isExactProjectChooserWindowTitle(windowTitle)
            && emptyProjectLabelCount == 1
            && chooseButtonCount == 1
            && chooseEnabled
    }

    private static func isExactProjectChooserWindowTitle(_ title: String?) -> Bool {
        AXLocalePolicy.projectChooserWindowTitle.matches(title, mode: .exactStrict)
    }

    static func isExactEmptyProjectLabel(title: String?, value: String?) -> Bool {
        AXLocalePolicy.projectChooserEmptyProjectLabel.matches(title, mode: .exactStrict)
            || AXLocalePolicy.projectChooserEmptyProjectLabel.matches(value, mode: .exactStrict)
    }

    /// The one reading of Logic's arrange-window title: `<project> - <view>`, split at the view
    /// suffix Logic appends in its own UI language. Nil when the title carries no suffix the
    /// policy knows, or when nothing non-empty stands in front of it.
    ///
    /// The suffix is localized. Measured live: `Untitled 55 - Tracks` in English,
    /// `Untitled 55 - 트랙` in Korean. Hard-coding the English form made project.new report
    /// failure for a project it had just created on every non-English Logic (#516). Exactly ONE
    /// trailing suffix is taken, and only the last one: a project a user named `Take 2 - Tracks`
    /// is titled `Take 2 - Tracks - Tracks`, and its name is `Take 2 - Tracks`.
    ///
    /// `project.new` witnesses a created project by the presence of this split, and
    /// `logic://project/info` names the project by its first half (#1022); both read the title
    /// through here so they cannot disagree about what an arrange window is.
    static func arrangeWindowTitleComponents(_ title: String) -> (projectName: String, viewSuffix: String)? {
        #if DEBUG
        LanguageTrace.parses("arrangeWindowTitle", title)
        #endif
        let normalized = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for label in AXLocalePolicy.arrangeWindowTitleSuffix.labels {
            let suffix = " - " + label
            if normalized.hasSuffix(suffix), normalized.count > suffix.count {
                return (projectName: String(normalized.dropLast(suffix.count)), viewSuffix: label)
            }
        }
        return nil
    }

    /// The project's own name as the arrange window's title reads it (#1022).
    ///
    /// `logic://project/info` used to report the whole title, so `name` changed with Logic's UI
    /// language — `lpm-locale-campaign - Tracks` in English, `… - Spuren` in German, `… - トラック`
    /// in Japanese — and the `prj_` descriptor `ProjectReferenceIssuance` builds from it changed
    /// with it. A title without a known suffix is returned as it reads, not guessed at: this
    /// removes a suffix the policy knows, it does not invent a project name.
    static func projectName(fromWindowTitle title: String) -> String {
        arrangeWindowTitleComponents(title)?.projectName ?? title
    }

    static func isCreatedProjectWindowTitle(_ title: String?) -> Bool {
        guard let title else { return false }
        return arrangeWindowTitleComponents(title) != nil
    }

    static func createdProjectWindowSelectionIsUnambiguous(
        windowTitle: String?,
        windowRole: String?,
        windowSubrole: String?
    ) -> Bool {
        windowRole == (kAXWindowRole as String)
            && windowSubrole == (kAXStandardWindowSubrole as String)
            && isCreatedProjectWindowTitle(windowTitle)
    }

    /// A mandatory sheet disappearing is an input to verification, not a fact
    /// about the Project. Only a subsequent positive track-count observation
    /// permits the response to say that the mandatory track was created.
    static func mandatoryTrackCreationWasObserved(
        sheetGoneObserved: Bool,
        observedTrackCount: Int
    ) -> Bool {
        sheetGoneObserved && observedTrackCount > 0
    }

    private static func exactCreatedProjectWindow(
        runtime: AXLogicProElements.Runtime
    ) -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        var candidates: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) ?? []
        if candidates.isEmpty,
           let main: AXUIElement = AXHelpers.getAttribute(
               app, kAXMainWindowAttribute as String, runtime: runtime.ax
           ) {
            candidates = [main]
        }
        let matches = candidates.filter { window in
            createdProjectWindowSelectionIsUnambiguous(
                windowTitle: AXHelpers.getTitle(window, runtime: runtime.ax),
                windowRole: AXHelpers.getRole(window, runtime: runtime.ax),
                windowSubrole: AXHelpers.getAttribute(
                    window, kAXSubroleAttribute as String, runtime: runtime.ax
                )
            )
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// `nil` means `AXWindows` was never successfully read — a non-array
    /// payload or a failed call — and that is not the same fact as "the app
    /// currently vends zero windows". Collapsing the two into `[]` made a
    /// pending-project receipt claim an empty window list when the read
    /// simply never happened.
    private static func observedWindowTitles(
        runtime: AXLogicProElements.Runtime
    ) -> [String]? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        switch AXHelpers.getAXUIElementArrayRead(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) {
        case .success(.elements(let windows)):
            return windows.compactMap { AXHelpers.getTitle($0, runtime: runtime.ax) }
        case .success(.absent):
            // A successful absent value is a legitimate zero-windows answer
            // for this best-effort receipt field.
            return []
        case .success(.malformed), .failure:
            return nil
        }
    }

    static func projectNewPendingReadbackEnvelope(
        mandatoryTrackCreated: Bool,
        observedWindowTitles: [String]?,
        observationBudgetMs: Int,
        observedDocumentPath: String? = nil,
        witnessSummary: ModalReconcileWitnessSummary? = nil,
        modalUnreadableReason: ModalReadFailure? = nil,
        modalSheetScanFailureDetail: ModalSheetScanFailureDetail? = nil,
        newTrackSheetCleanup: NewTrackSheetCleanup? = nil
    ) -> String {
        var extras: [String: Any] = [
            "operation": "project.new",
            "method": "accessibility",
            "selection": AXLocalePolicy.projectChooserEmptyProjectLabel.canonical,
            "phase": "created_project_window_pending",
            "mandatory_track_created": mandatoryTrackCreated,
            "observation_budget_ms": observationBudgetMs,
            "write_attempted": true,
            "safe_to_retry": false,
        ]
        if let observedDocumentPath { extras["observed_document_path"] = observedDocumentPath }
        if let observedWindowTitles {
            extras["observed_window_titles"] = observedWindowTitles
        } else {
            // The window list was never successfully read. Say so explicitly
            // rather than omitting it silently, so this is distinguishable
            // from a caller who simply forgot to check for the key.
            extras["observed_window_titles_unread"] = true
        }
        if let witnessSummary {
            extras["modal_reconciliation_witness"] = witnessSummary.envelopeValue
        }
        if let modalUnreadableReason {
            // This is an incomplete observation, not a discovered unknown
            // sheet. Reissuing project.new remains unsafe after its write
            // boundary, but the bounded observer retried this read throughout
            // its budget.
            extras["modal_observation"] = "incomplete"
            modalUnreadableReason.apply(to: &extras)
            // See mergeReconcileExtras: a sheet-scan failure carrying no companion detail says so
            // rather than omitting the field, because an omitted field reads as "no unreadable node".
            if let modalSheetScanFailureDetail {
                extras["reconciled_modal_unreadable_node"] = modalSheetScanFailureDetail.envelopeValue
            } else if modalUnreadableReason.originatesInSheetScan {
                extras["reconciled_modal_unreadable_node"] = ModalSheetScanFailureDetail.unrecordedEnvelopeValue
            }
        }
        if let newTrackSheetCleanup {
            extras["new_track_sheet_cleanup"] = newTrackSheetCleanup.envelopeValue
        }
        return HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: extras
        )
    }

    static func createEmptyProjectFromChooser(
        runtime: AXLogicProElements.Runtime = .production,
        openedHere: Bool = false,
        observationAttempts: Int = 80,
        observationDelayNanoseconds: UInt64 = 250_000_000
    ) async -> ChannelResult {
        guard let window = exactEmptyProjectChooserWindow(runtime: runtime) else {
            return .error("Logic's project chooser is not visible")
        }
        let chooseButtons = AXHelpers.findAllDescendants(
            of: window, role: kAXButtonRole as String, maxDepth: 12, outsideContentTables: true, runtime: runtime.ax
        ).filter { AXLocalePolicy.projectChooserCommitButton.matches(AXHelpers.getTitle($0, runtime: runtime.ax), mode: .exactStrict) }
        let chooseEnabled: Bool = chooseButtons.first.flatMap {
            AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
        } ?? false

        guard chooseButtons.count == 1, chooseEnabled, let chooseButton = chooseButtons.first else {
            return .error("Logic's project chooser is not the exact enabled Empty Project selection")
        }
        guard !Task.isCancelled, OperationTraceContext.admitMenuChoice() else {
            var facts: [String: Any] = ["operation": "project.new", "write_attempted": openedHere,
                                        "new_picked": openedHere, "choose_pressed": false]
            if openedHere, let held = exactEmptyProjectChooserWindow(runtime: runtime), CFEqual(held, window) {
                let cancel = AXHelpers.findAllDescendants(of: held, role: kAXButtonRole as String, maxDepth: 12,
                    outsideContentTables: true, runtime: runtime.ax).filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, mode: .exactStrict, runtime: runtime.ax)
                }
                if cancel.count == 1, AXHelpers.getAttribute(cancel[0], kAXEnabledAttribute, runtime: runtime.ax) as Bool? == true {
                    Press.once(cancel[0], runtime: runtime.ax)
                } else {
                    _ = AXHelpers.performAction(held, kAXCancelAction as String, runtime: runtime.ax)
                }
                if let app = AXLogicProElements.appRoot(runtime: runtime),
                   let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute, runtime: runtime.ax) {
                    facts["chooser_closed"] = !windows.contains { CFEqual($0, held) }
                }
            }
            return .error(HonestContract.encodeStateC(error: OperationTraceContext.menuChoiceError,
                hint: "Stopped before choosing the Empty Project template.", extras: facts))
        }
        // The answer is not consulted, as for File > New: the project window decides (#1991).
        _ = AXHelpers.performAction(chooseButton, kAXPressAction as String, runtime: runtime.ax)
        return await observeProjectCreationOutcome(
            runtime: runtime,
            selection: AXLocalePolicy.projectChooserEmptyProjectLabel.canonical,
            observationAttempts: observationAttempts,
            observationDelayNanoseconds: observationDelayNanoseconds
        )
    }

    /// Watch for the project a `project.new` was asked to create, from whichever route produced it.
    ///
    /// Split out of `createEmptyProjectFromChooser` so the direct-creation route can reuse it. Logic
    /// does not always answer `File ▸ New` with the template chooser: on a machine where the chooser
    /// is skipped it creates the untitled project immediately and presents only the mandatory New
    /// Track sheet. That is the SAME outcome the chooser route reaches one step later, and it needs
    /// the same handling — the sheet reconciliation, the arrange-window witness, and the honest
    /// State B that leaves the independent Project-resource readback to the caller.
    static func observeProjectCreationOutcome(
        runtime: AXLogicProElements.Runtime,
        selection: String,
        observationAttempts: Int = 80,
        observationDelayNanoseconds: UInt64 = 250_000_000,
        newTrackSheetCleanupAttempts: Int = 10,
        zeroTrackSettleObservations: Int = 12
    ) async -> ChannelResult {
        // Some Creator Studio builds open a zero-track Project directly, while
        // others expose Logic's mandatory New Track sheet. Reuse the existing
        // structural classifier for the sheet path: it only clicks Create when
        // the sheet is identified as mandatoryNewTrack; unknown sheets fail
        // closed. In either path, an exact English arrange-window title is the
        // bounded AX witness that the exact Empty Project selection completed.
        // The caller still performs independent Project-resource readback
        // before saving.
        // A stale bound-sheet reference does not establish project causation.
        // Keep the sheet-disappearance observation separate until a subsequent
        // AX track count positively observes the mandatory track.
        var mandatoryTrackSheetGone = false
        var createdTrack = false
        var witnessSummary: ModalReconcileWitnessSummary?
        // A mandatory New Track description can arrive before its Create
        // control is published. Keep polling in that state, but once a direct
        // Create press has been issued, do not press that modal kind again.
        // Subsequent passes are observations only; this preserves the
        // per-modal-kind action latch while leaving the delayed-control path
        // a chance to become actionable.
        var mandatoryTrackCreateActionAttempted = false
        var mandatoryTrackCreateActionFailure: AXHelpers.AXActionError?
        var lastModalUnreadableReason: ModalReadFailure?
        // #549: mirrors `lastModalUnreadableReason` at every site that sets/
        // clears it, so the unknown-sheet envelope below can also name the
        // exact node/scan behind the failure.
        var lastModalSheetScanFailureDetail: ModalSheetScanFailureDetail?
        // #883: the last COMPLETE observation saw this operation's New Track sheet. If the budget
        // then runs out on unreadable polls, that sheet may still be up at the give-up point.
        var lastCompleteObservationWasNewTrackSheet = false
        // #883: whether any complete observation has seen the New Track sheet, and how many
        // complete observations have since found the new window with no track and no sheet.
        var newTrackSheetSeen = false
        var zeroTrackSettlePolls = 0
        let attempts = max(1, observationAttempts)
        for attempt in 0..<attempts {
            try? await Task.sleep(nanoseconds: observationDelayNanoseconds)
            let outcome: ModalReconcileOutcome
            if mandatoryTrackCreateActionAttempted {
                outcome = observeModalAfterMutation(isDeleteContext: false, runtime: runtime)
            } else {
                outcome = await reconcileAfterMutation(isDeleteContext: false, runtime: runtime)
            }

            // A no-modal classifier result is clean only when all modal sources
            // were readable. In particular, a failed auxiliary sheet-host scan
            // must poll again rather than becoming an invented `unknownSheet` or
            // allowing the project-window path to certify a clean blocker set.
            if !outcome.modalObservationIsComplete {
                if let unreadableReason = outcome.unreadableReason {
                    lastModalUnreadableReason = unreadableReason
                    lastModalSheetScanFailureDetail = outcome.sheetScanFailureDetail
                }
                continue
            }
            // Do not carry a transient, already-resolved scan failure into a
            // later complete observation's final envelope.
            lastModalUnreadableReason = nil
            lastModalSheetScanFailureDetail = nil
            lastCompleteObservationWasNewTrackSheet = outcome.kind == .mandatoryNewTrack

            switch outcome.kind {
            case .mandatoryNewTrack:
                newTrackSheetSeen = true
                if let observedWitnessSummary = outcome.witnessSummary {
                    witnessSummary = observedWitnessSummary
                }
                if let actionFailure = outcome.actionFailure {
                    mandatoryTrackCreateActionFailure = actionFailure
                }
                if outcome.actionAttempted {
                    mandatoryTrackCreateActionAttempted = true
                }
                // Two facts, and neither alone is the conclusion. `observedGone` says the sheet THIS
                // run captured is gone — an invalidated element is the only signal macOS gives for a
                // destroyed one. `blockerSetClear` says no blocker is present NOW, which a scan can
                // report without ever having seen our sheet leave. Latching on the second alone
                // certifies a dismissal this run cannot attribute to itself; latching on the first
                // alone ignores a different sheet that arrived in its place.
                if outcome.witnessSummary?.observedGone == true
                    && outcome.witnessSummary?.blockerSetClear == true {
                    mandatoryTrackSheetGone = true
                } else if attempt + 1 == attempts {
                    var extras: [String: Any] = [
                        "operation": "project.new",
                        "method": "accessibility",
                        "selection": selection,
                        "phase": "mandatory_track_create_unconfirmed",
                        "write_attempted": true,
                        "safe_to_retry": false,
                    ]
                    if let witnessSummary {
                        extras["modal_reconciliation_witness"] = witnessSummary.envelopeValue
                    }
                    if let actionFailure = mandatoryTrackCreateActionFailure {
                        extras["reconcile_action_error"] = actionFailure.diagnosticLabel
                    }
                    // #883: giving up here used to leave this operation's own sheet on screen, and
                    // the next create was refused `preflight_blocking_dialog`. Dismiss it and say
                    // what a re-read saw; the state stays B because Create may have landed.
                    let cleanup = await dismissOwnedNewTrackSheet(
                        runtime: runtime,
                        observationAttempts: newTrackSheetCleanupAttempts,
                        observationDelayNanoseconds: observationDelayNanoseconds
                    )
                    extras["new_track_sheet_cleanup"] = cleanup.envelopeValue
                    return .error(HonestContract.encodeStateB(
                        reason: .readbackUnavailable,
                        extras: extras
                    ))
                } else {
                    // This poll's own classification just read `.mandatoryNewTrack` — a blocker is
                    // present RIGHT NOW, whether it is the same sheet still lingering or a genuine
                    // replacement. A latch set by an EARLIER poll's gone+clear pair is a memory, not
                    // an observation, and it cannot outrank what this poll just saw. Reset it so the
                    // fallthrough below never certifies a live blocker as absent; only a poll that
                    // itself proves gone+clear (above) may set it true again.
                    mandatoryTrackSheetGone = false
                }
                if !mandatoryTrackSheetGone {
                    // A description-only classification is safe, but it does
                    // not prove that Create has appeared yet. Do not turn that
                    // no-op pass into a terminal State B; another bounded
                    // observation may resolve the direct element and press it
                    // exactly once.
                    continue
                }
            case .unknownSheet:
                // A fail-closed modal read with an unreadable cause must not
                // certify the project as clean, but it is also not evidence
                // that a future poll cannot identify the mandatory sheet.
                // Keep the bounded observer alive; a persistent unknown sheet
                // still ends in State B below without any unchecked action.
                if let unreadableReason = outcome.unreadableReason {
                    lastModalUnreadableReason = unreadableReason
                    lastModalSheetScanFailureDetail = outcome.sheetScanFailureDetail
                }
                guard attempt + 1 == attempts else { continue }
                var extras: [String: Any] = [
                    "operation": "project.new",
                    "method": "accessibility",
                    "selection": selection,
                    "phase": "unexpected_blocking_sheet",
                    "sheet_kind": String(describing: outcome.kind),
                    "write_attempted": true,
                    "safe_to_retry": false,
                ]
                if let lastModalUnreadableReason {
                    lastModalUnreadableReason.apply(to: &extras)
                }
                // See mergeReconcileExtras: an omitted field would read as "no unreadable node".
                if let lastModalSheetScanFailureDetail {
                    extras["reconciled_modal_unreadable_node"] = lastModalSheetScanFailureDetail.envelopeValue
                } else if lastModalUnreadableReason?.originatesInSheetScan == true {
                    extras["reconciled_modal_unreadable_node"] = ModalSheetScanFailureDetail.unrecordedEnvelopeValue
                }
                return .error(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras
                ))
            case .deleteConfirm:
                return .error(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: [
                        "operation": "project.new",
                        "method": "accessibility",
                        "selection": selection,
                        "phase": "unexpected_blocking_sheet",
                        "sheet_kind": String(describing: outcome.kind),
                        "write_attempted": true,
                        "safe_to_retry": false,
                    ]
                ))
            case .informationalAlert, .strayMenu:
                // This poll OBSERVED a live blocker. `reconcileAfterMutation`
                // above may have just attempted to acknowledge/escape it, but
                // an attempted action is not proof it closed — the very next
                // read could still see the same alert or a replacement one.
                // Falling through here would let a still-open one-button
                // warning or contextual menu certify the arrange window /
                // track count as if nothing were blocking. Only a later
                // `.none` observation may do that; keep polling until one
                // arrives, or report the persistent blocker honestly once the
                // observation budget is exhausted.
                guard attempt + 1 == attempts else { continue }
                var extras: [String: Any] = [
                    "operation": "project.new",
                    "method": "accessibility",
                    "selection": selection,
                    "phase": "blocking_dialog_unconfirmed",
                    "write_attempted": true,
                    "safe_to_retry": false,
                ]
                mergeReconcileExtras(
                    &extras,
                    kind: outcome.kind,
                    action: attemptedReconcileActionLabel(outcome),
                    newTrackAutoConfirmed: false,
                    witnessSummary: outcome.witnessSummary,
                    refusal: outcome.refusal,
                    actionFailure: outcome.actionFailure,
                    unreadableReason: outcome.unreadableReason,
                    sheetScanFailureDetail: outcome.sheetScanFailureDetail
                )
                return .error(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras
                ))
            case .none:
                break
            }
            // `allTrackHeaders` is the project-level fact we can safely report:
            // do not promote a successful Create request or a stale sheet alone
            // into `mandatory_track_created`.
            let observedTrackCount = AXLogicProElements.allTrackHeaders(runtime: runtime).count
            if mandatoryTrackCreationWasObserved(
                sheetGoneObserved: mandatoryTrackSheetGone,
                observedTrackCount: observedTrackCount
            ) {
                createdTrack = true
            }
            // When this route exposed the mandatory sheet, the positive count
            // is the observable gate for its track fact. Keep polling while it
            // settles rather than turning the absence of `performed` into an
            // immediate hard failure before the count can be read.
            if mandatoryTrackSheetGone, !createdTrack {
                guard attempt + 1 == attempts else { continue }
                var extras: [String: Any] = [
                    "operation": "project.new",
                    "method": "accessibility",
                    "selection": selection,
                    "phase": "mandatory_track_count_unconfirmed",
                    "write_attempted": true,
                    "safe_to_retry": false,
                ]
                if let witnessSummary {
                    extras["modal_reconciliation_witness"] = witnessSummary.envelopeValue
                }
                return .error(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras
                ))
            }
            // #883: Logic can publish the new window before it attaches the mandatory New Track
            // sheet. On a zh_TW Logic 12.3, 2026-09-26, the first poll found the window with no
            // sheet at 250 ms, this returned the project as open, and the sheet then came up and
            // refused the next create. A window with no track and no sheet seen yet is that moment
            // as much as it is a finished zero-track project, so it must stay so for a settle span.
            if !newTrackSheetSeen, observedTrackCount == 0,
               zeroTrackSettlePolls < zeroTrackSettleObservations, attempt + 1 < attempts {
                zeroTrackSettlePolls += 1
                continue
            }
            if let current = exactCreatedProjectWindow(runtime: runtime) {
                var extras: [String: Any] = [
                    "operation": "project.new",
                    "method": "accessibility",
                    "selection": selection,
                    "phase": "created_project_window_observed",
                    "window_title": AXHelpers.getTitle(current, runtime: runtime.ax) ?? "",
                    "document_path": projectPath(of: current, runtime: runtime) as Any? ?? NSNull(),
                    "mandatory_track_created": createdTrack,
                    "observation_elapsed_ms": (attempt + 1) * Int(observationDelayNanoseconds / 1_000_000),
                    "write_attempted": true,
                    "safe_to_retry": false,
                ]
                if let witnessSummary {
                    extras["modal_reconciliation_witness"] = witnessSummary.envelopeValue
                }
                // Everything this command promises was read back: Logic had no document before, no sheet or
                // alert is open now, this window belongs to a document with a path, and the track that the
                // sheet asks for is there. Without a path or a track the result stays unproven.
                if createdTrack, projectPath(of: current, runtime: runtime) != nil {
                    return .success(HonestContract.encodeStateA(extras: extras))
                }
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras
                ))
            }
        }
        // The exact Choose press already crossed the write boundary. Creator
        // Studio may publish the generated Project bundle before its standard
        // arrange window stabilizes in AX. Report an honest State B and let the
        // qualification orchestrator perform its independent, run-owned
        // Project-resource readback; never misclassify this as a pre-write C or
        // trigger another project.new attempt.
        let cleanup: NewTrackSheetCleanup? = lastCompleteObservationWasNewTrackSheet && !mandatoryTrackSheetGone
            ? await dismissOwnedNewTrackSheet(
                runtime: runtime,
                observationAttempts: newTrackSheetCleanupAttempts,
                observationDelayNanoseconds: observationDelayNanoseconds
            )
            : nil
        return .success(projectNewPendingReadbackEnvelope(
            mandatoryTrackCreated: createdTrack,
            observedWindowTitles: observedWindowTitles(runtime: runtime),
            observationBudgetMs: attempts * Int(observationDelayNanoseconds / 1_000_000),
            observedDocumentPath: exactCreatedProjectWindow(runtime: runtime).flatMap {
                projectPath(of: $0, runtime: runtime)
            },
            witnessSummary: witnessSummary,
            modalUnreadableReason: lastModalUnreadableReason,
            modalSheetScanFailureDetail: lastModalSheetScanFailureDetail,
            newTrackSheetCleanup: cleanup
        ))
    }

    // MARK: - Save As via AX Dialog

    static func saveAsDialogSelectionIsUnambiguous(
        containerRole: String?,
        containerSubrole: String?,
        windowTitle: String?,
        filenameFieldCount: Int,
        saveButtonCount: Int,
        saveEnabled: Bool,
        cancelButtonCount: Int,
        packageRadioCount: Int,
        folderRadioCount: Int
    ) -> Bool {
        let exactContainer = containerRole == (kAXSheetRole as String)
            || (containerRole == (kAXWindowRole as String)
                && containerSubrole == (kAXDialogSubrole as String))
        return exactContainer
            && AXLocalePolicy.savePanelWindowTitle.matches(windowTitle ?? "", mode: .exact)
            && filenameFieldCount == 1
            && saveButtonCount == 1
            && saveEnabled
            && cancelButtonCount == 1
            && packageRadioCount == 1
            && folderRadioCount == 1
    }

    /// What the dismissal attempt actually observed (#604).
    ///
    /// The first cut of this asserted "the panel, if one opened, has been dismissed" without ever
    /// looking. That is the defect class this repository cares most about: an absence published as a
    /// claim. So the caller is told what was counted before and after, not what was hoped for.
    struct PanelDismissal {
        /// -1 = the window list could not be read.
        let panelsBefore: Int
        /// -1 = the window list could not be read; only 0 means "confirmed gone".
        let panelsAfter: Int
        var cancelPresses = 0
        /// Titles of every dialog that was up when another one stood beside the panel; nothing was pressed then.
        var sideBySide: [String] = []

        var confirmedGone: Bool { panelsAfter == 0 }

        var summary: String {
            if !sideBySide.isEmpty, panelsAfter != 0 { return AccessibilityChannel.leftSideBySide(sideBySide) }
            if panelsBefore == 0 { return "No panel-shaped window was open before the cleanup, and none after." }
            if panelsAfter < 0 {
                return "The window list could not be read afterwards, so whether a panel remains is unknown."
            }
            if panelsAfter == 0 { return "Cancel cleared the \(panelsBefore) panel-shaped window(s) that were open." }
            return "Cancel was pressed \(cancelPresses) time(s), but \(panelsAfter) of \(panelsBefore) panel-shaped "
                + "window(s) are still open."
        }
    }

    /// A container the Save panel can be: a sheet, or a top-level window with the dialog subrole.
    static func isPanelContainer(_ element: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        let role = AXHelpers.getRole(element, runtime: runtime.ax)
        if role == (kAXSheetRole as String) { return true }
        guard role == (kAXWindowRole as String) else { return false }
        let subrole: String? = AXHelpers.getAttribute(element, kAXSubroleAttribute as String, runtime: runtime.ax)
        return subrole == (kAXDialogSubrole as String)
    }

    /// A window/sheet is "panel-shaped" if it is the modal surface a Save As leaves behind: the
    /// container role the classifier accepts, carrying the title Logic gives the panel. Deliberately
    /// looser than `saveAsDialogSelectionIsUnambiguous` — the point is to notice a panel that is
    /// still up, including the malformed one that could not be driven.
    ///
    /// #1917: judged from each container's own role, subrole and title only. The old count went
    /// through `saveAsDialogCandidateShapes`, which walked every candidate to depth 12 three times,
    /// Logic's main window included. `nil` means the window list could not be read: unknown, not
    /// "no panel".
    static func panelShapedSurfaces(runtime: AXLogicProElements.Runtime) -> [AXUIElement]? {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return nil }
        let windowsRead: Result<[AXUIElement]?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        )
        guard case .success(let read) = windowsRead else { return nil }
        func shaped(_ element: AXUIElement) -> Bool {
            isPanelContainer(element, runtime: runtime)
                && AXLocalePolicy.savePanelWindowTitle.matches(
                    AXHelpers.getTitle(element, runtime: runtime.ax) ?? "", mode: .exact
                )
        }
        var surfaces: [AXUIElement] = []
        for window in read ?? [] {
            if shaped(window) { surfaces.append(window) }
            for child in AXHelpers.getChildren(window, runtime: runtime.ax)
            where AXHelpers.getRole(child, runtime: runtime.ax) == (kAXSheetRole as String) && shaped(child) {
                surfaces.append(child)
            }
        }
        return surfaces
    }

    /// #1917: one save_as's time budget and the per-step timing log that shows where it went.
    ///
    /// The incident: the Save menu was pressed and nothing more was logged until the server's 303 s
    /// deadline, so nobody could say which step ate the time. Every step now logs its own duration,
    /// and every AX request made under the budget is refused once it is spent.
    /// The time save_as reads and sleeps on: the wall clock in production, a virtual one in tests,
    /// so what a budget allows does not depend on how loaded the machine is.
    struct SaveAsTime: Sendable {
        let now: @Sendable () -> Duration
        let sleep: @Sendable (UInt64) async -> Void

        static let wall: SaveAsTime = {
            let origin = ContinuousClock.now
            return SaveAsTime(
                now: { ContinuousClock.now - origin },
                sleep: { try? await Task.sleep(nanoseconds: $0) }
            )
        }()
    }

    final class SaveAsClock: @unchecked Sendable {
        let phase: String
        let budget: Duration
        private let time: SaveAsTime
        private let start: Duration
        private let deadline: Duration
        private let lock = NSLock()
        private var last: Duration
        private var recorded: [[String: Any]] = []
        private(set) var currentStep = "start"

        /// No new request starts after `budget - guardBand`, so the one already in flight (an AX
        /// message waits at most 2.5 s; an AppleScript is capped at the time left) still ends
        /// inside `budget`. The band is 3 s, or a quarter of a small budget.
        init(phase: String, budget: Duration, time: SaveAsTime = .wall) {
            self.phase = phase
            self.budget = budget
            self.time = time
            start = time.now()
            let band = min(Duration.seconds(3), budget / 4)
            deadline = start + budget - band
            last = start
        }

        /// Remaining time with `reserve` held back, e.g. for the confirming read after cleanup.
        func remainingSeconds(holding reserve: Double) -> Double { max(0, remainingSeconds - reserve) }

        /// The timeout for one AppleScript: what is left, capped; nil when too little is left to run.
        func scriptTimeout(cap: Double) -> Double? {
            let left = min(cap, remainingSeconds)
            return left >= 0.3 ? left : nil
        }

        var expired: Bool { time.now() >= deadline }
        var remainingSeconds: Double { max(0, Self.seconds(deadline - time.now())) }
        var elapsedMs: Int { Self.ms(time.now() - start) }
        var steps: [[String: Any]] { lock.withLock { recorded } }

        func mark(_ step: String, _ detail: String = "") {
            let now = time.now()
            let entry: [String: Any] = lock.withLock {
                let stepMs = Self.ms(now - last)
                last = now
                currentStep = step
                let entry: [String: Any] = [
                    "phase": phase, "step": step, "step_ms": stepMs, "total_ms": Self.ms(now - start),
                ]
                recorded.append(entry)
                return entry
            }
            Log.info(
                "save_as \(phase) step=\(step) step_ms=\(entry["step_ms"] ?? 0) total_ms=\(entry["total_ms"] ?? 0)"
                    + " budget_ms=\(Self.ms(budget))" + (detail.isEmpty ? "" : " \(detail)"),
                subsystem: "project"
            )
        }

        /// Sleep, but never past the deadline.
        func pause(_ nanoseconds: UInt64) async {
            let remaining = remainingSeconds
            guard remaining > 0 else { return }
            let capped = min(nanoseconds, UInt64(remaining * 1_000_000_000))
            await time.sleep(capped)
        }

        private static func seconds(_ d: Duration) -> Double {
            Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }

        private static func ms(_ d: Duration) -> Int { Int((seconds(d) * 1000).rounded()) }
    }

    /// Close every Save panel Logic has up, and confirm by looking that none is left (#604, #1917).
    ///
    /// Cancel is pressed only on buttons inside a panel-shaped surface, first on a sheet that is open
    /// over it (Go to Folder). No key is sent. `confirmRuntime` is unbudgeted: the final count must be a real read,
    /// never the "nothing read" a spent budget answers with.
    static func closeSavePanels(
        runtime: AXLogicProElements.Runtime,
        clock: SaveAsClock
    ) async -> PanelDismissal {
        // Everything here, the confirming read included, runs on `runtime`, which refuses requests
        // once `clock` runs out, so the cleanup cannot outlive its budget. The actions stop early
        // enough to leave `confirmReserve` for that read.
        let confirmReserve = min(6, clock.remainingSeconds / 3)
        var before: Int?
        var cancelPresses = 0
        var sideBySide: [String] = []
        var round = 0
        var actions = 0
        while actions < 6, round < 20, clock.remainingSeconds(holding: confirmReserve) > 0 {
            round += 1
            // Measured live (#1917): right after Save is pressed Logic is busy writing the project,
            // and the window list read waits out the 2.5 s AX timeout. Unreadable is not "gone":
            // wait and read again inside the budget.
            guard let panels = panelShapedSurfaces(runtime: runtime) else {
                clock.mark("windows_unreadable")
                await clock.pause(500_000_000)
                continue
            }
            if before == nil { before = panels.count }
            if panels.isEmpty { break }
            // Asked before every press: Cancel ends the dialog beside the panel too, and as confirmed.
            guard let dialogs = readDialogs(beside: panels, runtime: runtime) else {
                clock.mark("windows_unreadable")
                await clock.pause(500_000_000)
                continue
            }
            if !dialogs.beside.isEmpty {
                sideBySide = titles(dialogs.open, runtime: runtime)
                clock.mark("dialog_beside", "nothing pressed")
                break
            }
            actions += 1
            var pressed = 0
            for panel in panels {
                let sheet = AXHelpers.getChildren(panel, runtime: runtime.ax).first {
                    AXHelpers.getRole($0, runtime: runtime.ax) == (kAXSheetRole as String)
                }
                let buttons = panelControls(kAXButtonRole as String, in: sheet ?? panel, runtime: runtime).filter {
                    (sheet != nil && AXHelpers.getIdentifier($0, runtime: runtime.ax) == "CloseButton")
                        || AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, runtime: runtime.ax)
                }
                for button in buttons where AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax) {
                    pressed += 1
                }
            }
            cancelPresses += pressed
            await clock.pause(300_000_000)
            clock.mark("cancel_pressed", "presses=\(pressed)")
        }
        // A read that the spent budget refused answers "nothing", which must not pass for "no
        // panel": only a read that finished before the clock ran out counts.
        var after: [AXUIElement]?
        while after == nil, !clock.expired {
            let read = panelShapedSurfaces(runtime: runtime)
            after = clock.expired ? nil : read
            if after == nil { await clock.pause(500_000_000) }
        }
        clock.mark("panels_confirmed", "panels=\(after.map { String($0.count) } ?? "unread")")
        return PanelDismissal(
            panelsBefore: before ?? -1,
            panelsAfter: after?.count ?? -1,
            cancelPresses: cancelPresses,
            sideBySide: sideBySide
        )
    }

    /// Every open dialog, and those of them that are not among `own`; nil when Logic's windows did not read. While
    /// there is one beside, no panel is pressed, not even on Cancel: both make Logic go on with the other (LB-144).
    static func readDialogs(
        beside own: [AXUIElement], runtime: AXLogicProElements.Runtime
    ) -> (open: [AXUIElement], beside: [AXUIElement])? {
        readOpenProjects(runtime: runtime).map { read in
            (read.dialogs, read.dialogs.filter { dialog in !own.contains { CFEqual($0, dialog) } })
        }
    }

    static func leftSideBySide(_ titles: [String]) -> String {
        "These dialogs are open side by side: \(titles.joined(separator: ", ")). Neither was closed, "
            + "because closing the Save panel first makes Logic go on with the other one as if it were confirmed. "
            + "In Logic, cancel the other dialog first, then the Save panel."
    }

    static func titles(_ dialogs: [AXUIElement], runtime: AXLogicProElements.Runtime) -> [String] {
        dialogs.map { "\"\(AXHelpers.getTitle($0, runtime: runtime.ax) ?? "untitled")\"" }
    }

    /// The one key save_as sends: Return into the Go to Folder sheet, which closes by nothing else
    /// (`AXConfirm` on its field answers success and leaves it open). True only when the key went out: the
    /// sheet's path field has the focus and the panel, or the window that holds it, is Logic's front window.
    private static func confirmFolder(
        _ field: AXUIElement, in panel: AXUIElement, runtime: AXLogicProElements.Runtime, clock: SaveAsClock
    ) async -> Bool {
        let isWindow = AXHelpers.getRole(panel, runtime: runtime.ax) == (kAXWindowRole as String)
        let host: AXUIElement? = isWindow ? panel : AXHelpers.getAttribute(panel, kAXWindowAttribute as String, runtime: runtime.ax)
        guard let title = host.flatMap({ AXHelpers.getTitle($0, runtime: runtime.ax) }), !title.isEmpty else { return false }
        for _ in 0..<10 where !PanelKey.hasFocus(field, runtime: runtime) { await clock.pause(100_000_000) }
        guard PanelKey.hasFocus(field, runtime: runtime), let timeout = clock.scriptTimeout(cap: 5) else { return false }
        let result = await runtime.executeAppleScriptWithTimeout(PanelKey.confirm.script(to: title), timeout)
        return AppleScriptChannel.appleScriptResultText(from: result)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "sent"
    }

    /// The controls of one role in a Save panel, without its file browser's entries.
    private static func panelControls(
        _ role: String, in panel: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> [AXUIElement] {
        AXHelpers.findOutsideFileLists(in: panel, maxDepth: 12, runtime: runtime.ax)
            .filter { AXHelpers.getRole($0, runtime: runtime.ax) == role }
    }

    /// What each candidate window looked like to the classifier (#604).
    ///
    /// The refusal used to say only that no panel appeared. A rule with seven conjuncts reporting one
    /// bit cannot be diagnosed from its own output — it sent me to look at timing, and the timing was
    /// fine: the panel was on screen in 0.75s and failed a single clause.
    static func saveAsDialogCandidateShapes(
        runtime: AXLogicProElements.Runtime
    ) -> [[String: Any]] {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { return [] }
        var candidates: [AXUIElement] = AXHelpers.getAttribute(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) ?? []
        if let main = AXLogicProElements.mainWindow(runtime: runtime) {
            for child in AXHelpers.getChildren(main, runtime: runtime.ax) {
                let role = AXHelpers.getRole(child, runtime: runtime.ax)
                guard role == (kAXSheetRole as String) || role == (kAXWindowRole as String) else {
                    continue
                }
                if !candidates.contains(where: { CFEqual($0, child) }) { candidates.append(child) }
            }
        }
        return candidates.map { candidate in
            // #1917: a document window is never the panel, and walking its tree to depth 12 three
            // times is what made this diagnostic cost seconds per call. Name it and move on.
            guard isPanelContainer(candidate, runtime: runtime) else {
                return [
                    "title": AXHelpers.getTitle(candidate, runtime: runtime.ax) ?? "",
                    "role": AXHelpers.getRole(candidate, runtime: runtime.ax) ?? "",
                    "subrole": AXHelpers.getAttribute(
                        candidate, kAXSubroleAttribute as String, runtime: runtime.ax
                    ) as String? ?? "",
                    "descendants_walked": false,
                ]
            }
            let filenameFields = panelControls(kAXTextFieldRole as String, in: candidate, runtime: runtime).filter { AXHelpers.getDescription($0, runtime: runtime.ax) == "text field" }
            let buttons = panelControls(kAXButtonRole as String, in: candidate, runtime: runtime)
            let saveButtons = buttons.filter {
                AXLocalePolicy.elementMatches($0, AXLocalePolicy.saveConfirmationButton, runtime: runtime.ax)
            }
            let radios = panelControls(kAXRadioButtonRole as String, in: candidate, runtime: runtime)
            let enabled: Bool? = saveButtons.first.flatMap {
                AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
            }
            // #604 follow-up: `subrole` is one of the classifier's seven conjuncts, so omitting it
            // hides a failing clause from the very message meant to diagnose it. And `enabled ?? false`
            // reported an unread button as a *disabled* one — two different facts, one of them made up.
            return [
                "title": AXHelpers.getTitle(candidate, runtime: runtime.ax) ?? "",
                "role": AXHelpers.getRole(candidate, runtime: runtime.ax) ?? "",
                "subrole": AXHelpers.getAttribute(
                    candidate, kAXSubroleAttribute as String, runtime: runtime.ax
                ) as String? ?? "",
                // #606: this dump used the retired `AXDescription == "text field"` rule, which the
                // unit tests prove matches nothing on the measured panel — so a refusal kept telling
                // its reader the panel had no filename field while the classifier had already moved
                // to focus. Report BOTH: the count the classifier judges by, and the old one, which
                // is now only useful as evidence of the attribute gap.
                "filename_fields": filenameFieldCandidates(in: candidate, runtime: runtime).count,
                "text_fields_matching_retired_description_rule": filenameFields.count,
                "save_buttons": saveButtons.count,
                "save_enabled": enabled.map { $0 as Any } ?? "unread",
                "cancel_buttons": buttons.filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, runtime: runtime.ax)
                }.count,
                "package_radios": radios.filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.savePanelPackageRadio, runtime: runtime.ax)
                }.count,
                "folder_radios": radios.filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.savePanelFolderRadio, runtime: runtime.ax)
                }.count,
            ]
        }
    }

    /// The Save panel's filename field, identified by focus (#606).
    ///
    /// The old rule asked for `AXDescription == "text field"` and matched **nothing**, which read as
    /// "the panel has no filename field" and sent three separate investigations at the wrong target.
    /// The rule had been written from an AppleScript probe, and System Events *synthesises*
    /// `description` from `AXRoleDescription` when `AXDescription` is nil. Measured through the API
    /// this code actually uses:
    ///
    /// ```
    ///                   System Events `description`   raw AXDescription   AXRoleDescription   AXFocused
    ///   search field    "search text field"           nil                 "search text field" false
    ///   FILENAME field  "text field"                  nil                 "text field"        true
    ///   tag editor      "tag editor"                  "tag editor"        "text field"        false
    /// ```
    ///
    /// `AXRoleDescription` picks two of the three and is localised, which #519 makes expensive.
    /// Focus picks exactly one, is not localised, and is the field a person would type into.
    static func filenameFieldCandidates(
        in container: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> [AXUIElement] {
        panelControls(kAXTextFieldRole as String, in: container, runtime: runtime).filter {
            (AXHelpers.getAttribute($0, kAXFocusedAttribute as String, runtime: runtime.ax) as Bool?) == true
        }
    }

    private static func exactSaveAsDialog(
        runtime: AXLogicProElements.Runtime
    ) -> AXUIElement? {
        // #1917: only panel-shaped containers are walked. The classifier's container and title
        // clauses reject every other window anyway, and walking Logic's main window to depth 12
        // three times per poll is the cost this used to pay on every one of its fifteen polls.
        let candidates = panelShapedSurfaces(runtime: runtime) ?? []
        let matches = candidates.filter { candidate in
            let filenameFields = filenameFieldCandidates(in: candidate, runtime: runtime)
            let buttons = panelControls(kAXButtonRole as String, in: candidate, runtime: runtime)
            let saveButtons = buttons.filter {
                AXLocalePolicy.elementMatches($0, AXLocalePolicy.saveConfirmationButton, runtime: runtime.ax)
            }
            let cancelButtons = buttons.filter {
                AXLocalePolicy.elementMatches($0, AXLocalePolicy.cancelButton, runtime: runtime.ax)
            }
            let saveEnabled: Bool = saveButtons.first.flatMap {
                AXHelpers.getAttribute($0, kAXEnabledAttribute as String, runtime: runtime.ax)
            } ?? false
            let radios = panelControls(kAXRadioButtonRole as String, in: candidate, runtime: runtime)
            return saveAsDialogSelectionIsUnambiguous(
                containerRole: AXHelpers.getRole(candidate, runtime: runtime.ax),
                containerSubrole: AXHelpers.getAttribute(
                    candidate, kAXSubroleAttribute as String, runtime: runtime.ax
                ),
                windowTitle: AXHelpers.getTitle(candidate, runtime: runtime.ax),
                filenameFieldCount: filenameFields.count,
                saveButtonCount: saveButtons.count,
                saveEnabled: saveEnabled,
                cancelButtonCount: cancelButtons.count,
                packageRadioCount: radios.filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.savePanelPackageRadio, runtime: runtime.ax)
                }.count,
                folderRadioCount: radios.filter {
                    AXLocalePolicy.elementMatches($0, AXLocalePolicy.savePanelFolderRadio, runtime: runtime.ax)
                }.count
            )
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Open the Save panel's "Go to Folder" sheet and return its one text field (#606).
    ///
    /// There is no AX attribute on this panel that sets its directory, and typing a POSIX path into
    /// the filename field does not navigate — it becomes the file's name. A "/" put into that field as
    /// its selected text opens the sheet, as typing it does, and no key is sent for it.
    private static func openGoToFolderSheet(
        in panel: AXUIElement,
        runtime: AXLogicProElements.Runtime,
        clock: SaveAsClock
    ) async -> AXUIElement? {
        func sheetField() -> AXUIElement? {
            let sheets = AXHelpers.getChildren(panel, runtime: runtime.ax).filter {
                AXHelpers.getRole($0, runtime: runtime.ax) == (kAXSheetRole as String)
            }
            for sheet in sheets {
                let fields = AXHelpers.findAllDescendants(
                    of: sheet, role: kAXTextFieldRole as String, maxDepth: 8, outsideContentTables: true, runtime: runtime.ax
                )
                if fields.count == 1 { return fields[0] }
            }
            return nil
        }
        let fields = filenameFieldCandidates(in: panel, runtime: runtime)
        guard fields.count == 1, AXHelpers.setAttribute(
            fields[0], kAXSelectedTextAttribute, "/" as CFTypeRef, runtime: runtime.ax
        ) else { return nil }
        for _ in 0..<15 where !clock.expired {
            await clock.pause(200_000_000)
            if let field = sheetField() { return field }
        }
        return nil
    }

    /// #1917: the server gives one call 303 s. A save_as — driving the panel AND closing it — must
    /// end well inside that, so the drive gets 60 s and the cleanup its own 20 s after it.
    static let saveAsDriveBudget: Duration = .seconds(60)
    static let saveAsCleanupBudget: Duration = .seconds(20)

    enum SaveAsOutcome {
        case saved(observed: String, via: String)
        case refused(HonestContract.FailureError, String, [String: Any])
    }

    static func saveAsViaAXDialog(
        path: String,
        runtime: AXLogicProElements.Runtime = .production,
        isFrontmost: @Sendable () -> Bool = ProcessUtils.Runtime.production.logicIsFrontmost,
        activateLogic: @Sendable () -> Bool = ProcessUtils.Runtime.production.activateLogicPro,
        sleepMicros: @Sendable (UInt32) -> Void = { usleep($0) },
        driveBudget: Duration = saveAsDriveBudget,
        cleanupBudget: Duration = saveAsCleanupBudget,
        time: SaveAsTime = .wall,
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        modificationDate: @escaping @Sendable (String) -> Date? = {
            (try? FileManager.default.attributesOfItem(atPath: $0)[.modificationDate]) as? Date
        }
    ) async -> ChannelResult {
        // Validate path before setting it into the AX dialog
        guard AppleScriptSafety.isValidProjectPath(path, requireExisting: false) else {
            return .error("save_as requires an absolute .logicx project path")
        }

        // #606: Logic disables its document-modifying File items while it is a background
        // application, so from an MCP client — which IS the frontmost app when it calls this — the
        // `Save As…` item is `AXEnabled=false` and pressing it does nothing while reporting success.
        // Refuse before touching anything if Logic cannot be brought forward: a non-ready result here
        // means no menu was pressed and no panel was opened.
        let preparation = FrontmostGate.prepare(
            isFrontmost: isFrontmost, activate: activateLogic, sleepMicros: sleepMicros
        )
        guard preparation.isReady else {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "save_as terminated before mutation because automatic Logic frontmost "
                    + "preparation failed; no menu was pressed and no panel was opened.",
                extras: [
                    "operation": "project.save_as",
                    "frontmost_preparation": preparation.rawValue,
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "automatic_frontmost_attempts_exhausted": true,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ))
        }

        let clock = SaveAsClock(phase: "drive", budget: driveBudget, time: time)
        clock.mark("frontmost_ready")
        // Every AX request in the drive is refused once the budget is spent (or the request is
        // cancelled), so no stuck panel can make a walk outlive the budget by more than the one
        // request already in flight.
        let driveRuntime = runtime.stopping(when: { [clock] in Task.isCancelled || clock.expired })

        // A bounce can have started since the request arrived.
        if let busy = await logicBusy(runtime: driveRuntime, pause: { await clock.pause(100_000_000) }) {
            return .error(HonestContract.encodeStateC(
                error: busy.error, hint: busy.hint + " No menu was pressed and nothing was typed.",
                extras: ["operation": "project.save_as", "requested": path, "write_attempted": false,
                         "safe_to_retry": false, "step_timings": clock.steps]
            ))
        }
        clock.mark("logic_idle")

        // Step 1: Trigger Save As via menu click.
        //
        // #519: this used to try a Korean literal and then an English one, which covers exactly two
        // of the languages Logic ships and fails silently in every other. Resolved through
        // AXLocalePolicy instead, so a newly measured label is added in one place rather than as
        // another literal here.
        let trigger = clickMenuItem(
            AXLocalePolicy.saveAsMenuItem, in: AXLocalePolicy.fileMenuBar, runtime: driveRuntime
        )
        clock.mark("menu_pressed", "ok=\(trigger.isSuccess)")
        guard trigger.isSuccess else {
            let ownedKeyboard = isFrontmost()
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Could not open the Save As panel: \(trigger.message)",
                extras: [
                    "write_attempted": false,
                    "frontmost_preparation": preparation.rawValue,
                    "logic_owned_the_keyboard": ownedKeyboard,
                    "menu_labels_tried": AXLocalePolicy.saveAsMenuItem.labels,
                    "menu_bar_labels_tried": AXLocalePolicy.fileMenuBar.labels,
                    "step_timings": clock.steps,
                ]
            ))
        }

        // From here a panel may be up, so every exit — success, refusal, budget, cancellation —
        // goes through the one cleanup below.
        var outcome = await driveSaveAsPanel(
            path: path, runtime: driveRuntime, clock: clock, fileExists: fileExists,
            modificationDate: modificationDate, isFrontmost: isFrontmost,
            preparation: preparation.rawValue
        )
        if case .refused(_, let hint, var extras) = outcome, clock.expired || Task.isCancelled {
            let cancelled = Task.isCancelled
            extras["underlying_refusal"] = hint
            extras["budget_exhausted_at_step"] = clock.currentStep
            outcome = .refused(
                cancelled ? .cancelled : .operationTimeout,
                cancelled
                    ? "save_as was cancelled after step \(clock.currentStep)."
                    : "save_as used its whole \(clock.budget) budget; the last completed step was "
                        + "\(clock.currentStep).",
                extras
            )
        }
        clock.mark("drive_done")

        // Unstructured on purpose: a cancelled request must still close what it opened, and a
        // child task would inherit the cancellation and have every AX request refused.
        let cleanupClock = SaveAsClock(phase: "cleanup", budget: cleanupBudget, time: time)
        let cleanupRuntime = runtime.stopping(when: { [cleanupClock] in cleanupClock.expired })
        let dismissal = await Task {
            await closeSavePanels(runtime: cleanupRuntime, clock: cleanupClock)
        }.value

        var timing: [String: Any] = [
            "step_timings": clock.steps + cleanupClock.steps,
            "drive_budget_ms": Int(driveBudget.components.seconds * 1000),
            "cleanup_budget_ms": Int(cleanupBudget.components.seconds * 1000),
            "panels_before_dismissal": dismissal.panelsBefore,
            "panels_after_dismissal": dismissal.panelsAfter,
            "panel_closed_confirmed": dismissal.confirmedGone,
            "cancel_presses": dismissal.cancelPresses,
        ]
        if !dismissal.sideBySide.isEmpty { timing["dialogs_side_by_side"] = dismissal.sideBySide }

        switch outcome {
        case .saved(let observed, let via):
            guard dismissal.confirmedGone else {
                timing["requested"] = path
                timing["observed"] = observed
                timing["write_attempted"] = true
                timing["safe_to_retry"] = false
                return .error(HonestContract.encodeStateC(
                    error: .unsupportedState,
                    hint: "A project appeared at \(observed), but a Save panel is still up after "
                        + "cleanup. " + dismissal.summary,
                    extras: timing
                ))
            }
            // State A needs the path read back from Logic itself, not only a file on disk.
            // Inside the cleanup budget, like everything after the drive: no time left means unread.
            var readback: String?
            if let timeout = cleanupClock.scriptTimeout(cap: 10) {
                readback = AppleScriptChannel.parseCurrentDocumentPath(
                    from: await runtime.executeAppleScriptWithTimeout(
                        AppleScriptChannel.currentDocumentPathScript(), timeout
                    )
                )
            }
            cleanupClock.mark("path_read_back", "read=\(readback != nil)")
            timing["requested"] = path
            timing["observed"] = observed
            timing["via"] = via
            timing["document_path_readback"] = readback ?? NSNull()
            guard let readback, AppleScriptChannel.projectPathsMatch(readback, observed) else {
                timing["write_attempted"] = true
                timing["safe_to_retry"] = false
                return .error(HonestContract.encodeStateC(
                    error: readback == nil ? .readbackUnavailable : .readbackMismatch,
                    hint: "A project appeared at \(observed), but Logic's front document reads "
                        + "\(readback ?? "nothing"), so the save cannot be confirmed as this document.",
                    extras: timing
                ))
            }
            return .success(HonestContract.encodeStateA(extras: timing))
        case .refused(let error, let hint, let extras):
            var all = extras.merging(timing) { mine, _ in mine }
            all["write_attempted"] = extras["write_attempted"] ?? false
            if all["write_attempted"] as? Bool == true || !dismissal.confirmedGone {
                all["safe_to_retry"] = false
            }
            return .error(HonestContract.encodeStateC(
                error: error, hint: hint + " " + dismissal.summary, extras: all
            ))
        }
    }

    /// A bounce command given while the Save panel opens puts its own dialog up beside it, and both run at
    /// once. Measured on 13.0: pressing Save or Cancel then confirmed the bounce dialog, which went on to its
    /// folder panel, and Save saved nothing. So the Save panel must be the only dialog for any press; what does
    /// not read counts as another.
    private static func dialogBeside(_ panel: AXUIElement, runtime: AXLogicProElements.Runtime) -> SaveAsOutcome? {
        let dialogs = readDialogs(beside: [panel], runtime: runtime)
        if let dialogs, dialogs.beside.isEmpty { return nil }
        return .refused(
            dialogs == nil ? .readbackUnavailable : .unsupportedState,
            dialogs == nil ? "Whether another dialog is open beside the Save panel could not be read. Save was not pressed."
                : "Logic opened another dialog beside the Save panel, such as a bounce's. Save was not pressed.",
            ["safe_to_retry": true]
        )
    }

    /// Steps 2–5 of save_as. Returns without touching the panel's lifetime: the caller closes it.
    private static func driveSaveAsPanel(
        path: String,
        runtime: AXLogicProElements.Runtime,
        clock: SaveAsClock,
        fileExists: @Sendable (String) -> Bool,
        modificationDate: @Sendable (String) -> Date?,
        isFrontmost: () -> Bool,
        preparation: String
    ) async -> SaveAsOutcome {
        // Creator Studio 12.3 exposes this panel as a top-level AXDialog rather
        // than a child sheet. Accept either representation, but only after the
        // exact structural classifier finds one unambiguous Save As surface.
        var dialog: AXUIElement?
        for _ in 0..<15 where !clock.expired {
            await clock.pause(200_000_000)
            dialog = exactSaveAsDialog(runtime: runtime)
            if dialog != nil { break }
        }
        clock.mark("panel_classified", "found=\(dialog != nil)")

        guard let saveDialog = dialog else {
            // Every candidate is described, including one whose title would not read. Dropping those
            // and then printing "none" was the same defect the message exists to cure: an absence
            // published as an observation.
            let shapes = saveAsDialogCandidateShapes(runtime: runtime)
            let described = shapes.map { "\($0)" }.joined(separator: " | ")
            // Measured 2026-08-19, four trials: with Logic backgrounded the very same menu press
            // opens NO panel at all (0 "Save" windows, 2/2), and with Logic frontmost it opens one
            // carrying 157 text fields (2/2). A refusal that omits which of those two worlds it was
            // in sends the next reader to the classifier when the panel was never there.
            let ownedKeyboard = isFrontmost()
            return .refused(
                .elementNotFound,
                "Save As panel was not recognised by the structural classifier. "
                    + "Candidates enumerated: \(shapes.count). "
                    + (shapes.isEmpty ? "" : "Shapes: \(described). ")
                    + "Logic owned the keyboard when the menu was pressed: \(ownedKeyboard).",
                [
                    "frontmost_preparation": preparation,
                    "logic_owned_the_keyboard": ownedKeyboard,
                    "candidates_enumerated": shapes.count,
                    "candidate_shapes": shapes,
                ]
            )
        }

        if let beside = dialogBeside(saveDialog, runtime: runtime) { return beside }

        // Step 3a: put the panel in the target DIRECTORY (#606).
        //
        // This panel does not navigate on a POSIX path typed into its filename field. Measured twice:
        // set the field to "~/Music/Logic/x.logicx" and confirm — by `AXConfirm` and by a
        // real Return — and both times Logic saved a project literally NAMED
        // ":Users:user:Music:Logic:x" into whatever folder the panel already had open.
        //
        // The panel's own "Go to Folder" sheet is what moves it, and that is a keystroke — there is no
        // AX attribute on the panel that sets its directory.
        let directory = (path as NSString).deletingLastPathComponent
        let goToFolder = await openGoToFolderSheet(in: saveDialog, runtime: runtime, clock: clock)
        clock.mark("goto_sheet", "found=\(goToFolder != nil)")
        guard let goToFolder else {
            return .refused(
                .elementNotFound,
                "The Save panel's \"Go to Folder\" sheet did not appear, so the panel could not be "
                    + "moved to \(directory). Nothing was saved: this panel writes a project NAMED "
                    + "after the path if the path is typed into the filename field instead.",
                ["directory": directory]
            )
        }
        AXHelpers.setAttribute(goToFolder, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax)
        guard AXHelpers.setAttribute(
            goToFolder, kAXValueAttribute, (directory + "/") as CFTypeRef, runtime: runtime.ax
        ) else {
            return .refused(
                .axWriteFailed,
                "Could not type \(directory) into the Save panel's \"Go to Folder\" sheet.",
                ["directory": directory]
            )
        }
        guard await confirmFolder(goToFolder, in: saveDialog, runtime: runtime, clock: clock) else {
            return .refused(
                .axWriteFailed,
                "Return was not sent to the Go to Folder sheet: the Save panel was not Logic's front "
                    + "window, or the sheet's field did not have the focus, when the key was due.",
                ["directory": directory]
            )
        }
        clock.mark("directory_entered")

        // The sheet must be GONE before the filename field is resolved. `filenameFieldCandidates`
        // searches the panel's descendants, and a still-open sheet has a focused text field of its
        // own — so without this wait the base name can be typed into the Go-to-Folder box.
        var sheetCleared = false
        for _ in 0..<15 where !clock.expired {
            await clock.pause(200_000_000)
            let sheets = AXHelpers.getChildren(saveDialog, runtime: runtime.ax).filter {
                AXHelpers.getRole($0, runtime: runtime.ax) == (kAXSheetRole as String)
            }
            if sheets.isEmpty { sheetCleared = true; break }
        }
        clock.mark("goto_sheet_closed", "cleared=\(sheetCleared)")
        guard sheetCleared else {
            return .refused(
                .axWriteFailed,
                "The Save panel's \"Go to Folder\" sheet stayed open after \(directory) was entered, "
                    + "so the panel's directory is unknown and the filename field cannot be told "
                    + "apart from the sheet's own field.",
                ["directory": directory]
            )
        }

        // Step 3b: the filename field takes the BASE NAME only. Logic appends the extension itself.
        let baseName: String = {
            let last = (path as NSString).lastPathComponent
            return last.hasSuffix(".logicx") ? String(last.dropLast(".logicx".count)) : last
        }()
        // Focus can move while the sheet comes and goes, so the field is resolved again here rather
        // than reused from the classification pass.
        let filenameFields = filenameFieldCandidates(in: saveDialog, runtime: runtime)
        guard filenameFields.count == 1, let filenameField = filenameFields.first else {
            return .refused(
                .elementNotFound,
                "Cannot resolve the filename field in the Save As panel: expected exactly one focused "
                    + "text field, found \(filenameFields.count).",
                ["focused_text_fields": filenameFields.count]
            )
        }
        guard AXHelpers.setAttribute(
            filenameField, kAXValueAttribute, baseName as CFTypeRef, runtime: runtime.ax
        ) else {
            return .refused(
                .axWriteFailed,
                "Could not type the base name \(baseName) into the Save As filename field.",
                ["base_name": baseName]
            )
        }
        // Confirm the text entry so the save panel updates its internal path state
        AXHelpers.performAction(filenameField, kAXConfirmAction, runtime: runtime.ax)
        await clock.pause(300_000_000)
        clock.mark("filename_entered")

        // With the panel's Folder radio on, Logic saves into a new folder named after the project.
        let pathInFolder = ((directory as NSString).appendingPathComponent(baseName) as NSString)
            .appendingPathComponent(baseName + ".logicx")
        let modifiedBefore: [String: Date?] = Dictionary(uniqueKeysWithValues: [
            path, path.hasSuffix(".logicx") ? path : path + ".logicx", pathInFolder,
        ].map { ($0, fileExists($0) ? modificationDate($0) : nil) }.reduce(into: [(String, Date?)]()) { acc, pair in
            if !acc.contains(where: { $0.0 == pair.0 }) { acc.append(pair) }
        })

        if let beside = dialogBeside(saveDialog, runtime: runtime) { return beside }

        // Step 4: Find and click Save button
        let saveButtons = panelControls(kAXButtonRole as String, in: saveDialog, runtime: runtime).filter {
            AXLocalePolicy.elementMatches($0, AXLocalePolicy.saveConfirmationButton, runtime: runtime.ax)
        }
        guard saveButtons.count == 1, let saveButton = saveButtons.first else {
            return .refused(
                .axWriteFailed,
                "Could not press the Save button: expected exactly one, found \(saveButtons.count).",
                ["save_buttons": saveButtons.count]
            )
        }
        // The written file decides, not the answer to the press (#1991).
        _ = AXHelpers.performAction(saveButton, kAXPressAction, runtime: runtime.ax)
        clock.mark("save_pressed")

        // Step 5: Verify the project was WRITTEN (up to 5s). A project already at the path —
        // the open document's own path, say — exists before Save is pressed, so existence alone
        // proves nothing there: it must also be newer than it was before the press.
        let pathWithExt = path.hasSuffix(".logicx") ? path : path + ".logicx"
        func written(_ candidate: String) -> Bool {
            guard fileExists(candidate) else { return false }
            guard let earlier = modifiedBefore[candidate] ?? nil else { return true }
            guard let now = modificationDate(candidate) else { return false }
            return now > earlier
        }
        for _ in 0..<25 where !clock.expired {
            await clock.pause(200_000_000)
            if written(path) {
                clock.mark("file_observed")
                return .saved(observed: path, via: "save-dialog")
            }
            if written(pathInFolder) {
                clock.mark("file_observed")
                return .saved(observed: pathInFolder, via: "save-dialog-in-folder")
            }
        }
        if written(pathWithExt) {
            clock.mark("file_observed")
            return .saved(observed: pathWithExt, via: "save-dialog-with-ext")
        }
        clock.mark("file_missing")
        return .refused(
            .axWriteFailed,
            "Save was pressed, but no write at \(path) or \(pathInFolder) was confirmed within 5s. A save may still complete "
                + "(a project already there must be newer than before Save was pressed).",
            ["requested": path, "base_name": baseName, "directory": directory, "write_attempted": true]
        )
    }

    /// Locale-resolved menu click (#519). Same gate as the literal overload: an item whose
    /// `AXEnabled` does not read `true` is refused rather than pressed, because a press on a disabled
    /// item reports success.
    static func clickMenuItem(
        _ item: AXLocalePolicy.LabelSet,
        in menuBar: AXLocalePolicy.LabelSet,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        switch pressMenuItem(item, in: menuBar, runtime: runtime) {
        case .pressed: return .success("{\"menu_clicked\":\"\(item.canonical)\"}")
        // It may have worked, so the caller reads what the press was for (#1991).
        case .refused(let status):
            return .success("{\"menu_clicked\":\"\(item.canonical)\",\"ax_status\":\"\(status)\"}")
        case .notPressed(let reason): return .error(reason)
        }
    }

    /// What became of one press on a menu item.
    enum MenuItemPress: Equatable {
        case pressed
        /// AX reported the press as failed. The item may have acted all the same.
        case refused(status: String)
        /// The item was missing or not enabled, so nothing was pressed.
        case notPressed(String)
    }

    static func pressMenuItem(
        _ item: AXLocalePolicy.LabelSet,
        in menuBar: AXLocalePolicy.LabelSet,
        runtime: AXLogicProElements.Runtime = .production
    ) -> MenuItemPress {
        guard let element = AXLogicProElements.menuItem(
            labelPath: [menuBar, item], runtime: runtime
        ) else {
            return .notPressed(
                "Cannot find menu item: any of \(menuBar.labels) > any of \(item.labels)"
            )
        }
        let enabled: Bool? = AXHelpers.getAttribute(
            element, kAXEnabledAttribute as String, runtime: runtime.ax
        )
        guard enabled == true else {
            let observed = enabled.map(String.init) ?? "unreadable"
            return .notPressed(
                "Refusing to press menu item \(item.canonical): AXEnabled is \(observed). "
                + "Logic disables its document-modifying File items while it is a background "
                + "application, and pressing a disabled item reports success without doing anything, "
                + "so an unreadable answer is refused for the same reason a false one is."
            )
        }
        switch AXHelpers.performActionResult(element, kAXPressAction, runtime: runtime.ax) {
        case .success: return .pressed
        case .failure(let error): return .refused(status: error.diagnosticLabel)
        }
    }

    private static func clickMenuItem(
        _ itemTitle: String,
        menuName: String,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        guard let item = AXLogicProElements.menuItem(path: [menuName, itemTitle], runtime: runtime) else {
            return .error("Cannot find menu item: \(menuName) > \(itemTitle)")
        }
        // #606: pressing a DISABLED menu item reports success and does nothing. Logic disables its
        // document-modifying File items while it is a background application — measured: with another
        // app frontmost `Save As…` is `AXEnabled=false` (2/2) while `Open…` stays true, so this is a
        // property of the item, not of AX menu presses in general. The press then returned true, the
        // caller inferred the panel was coming, and fifteen polls later reported a panel it had never
        // caused. An AX return code is not evidence of an effect; `AXEnabled` is the pre-gate.
        // Strict, matching this tree's other actuation gate (`menuItemEnabledForActuation`):
        // ENABLED means the attribute read and said true. An unreadable attribute is not evidence
        // that the item is pressable — treating it as permission would leave exactly the hole this
        // gate exists to close, since the press then reports success either way.
        let enabled: Bool? = AXHelpers.getAttribute(
            item, kAXEnabledAttribute as String, runtime: runtime.ax
        )
        guard enabled == true else {
            let observed = enabled.map(String.init) ?? "unreadable"
            return .error(
                "Refusing to press menu item \(menuName) > \(itemTitle): AXEnabled is \(observed). "
                + "Logic disables its document-modifying File items while it is a background "
                + "application, and pressing a disabled item reports success without doing anything, "
                + "so an unreadable answer is refused for the same reason a false one is."
            )
        }
        guard AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax) else {
            return .error("Failed to click: \(menuName) > \(itemTitle)")
        }
        return .success("{\"menu_clicked\":\"\(itemTitle)\"}")
    }

    // MARK: - Project

    static func defaultGetProjectInfo(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        guard case .found(let window) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime) else {
            return .error("Cannot locate Logic Pro main window")
        }
        // Best-effort mainWindow may return the sole Open/Save dialog. Its
        // title is not project metadata, including through the direct fallback.
        let subroleRead: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            window, kAXSubroleAttribute as String, runtime: runtime.ax)
        if case .failure(let status) = subroleRead, !status.isDefinitiveAbsence {
            return .error("Cannot read Logic Pro window classification")
        }
        if case .success(.some(let subrole)) = subroleRead,
           subrole == (kAXDialogSubrole as String) || subrole == (kAXSystemDialogSubrole as String) {
            return .error("Cannot read project information from a dialog window")
        }
        let titleRead: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            window, kAXTitleAttribute as String, runtime: runtime.ax)
        guard case .success(.some(let title)) = titleRead,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error("Cannot read Logic Pro project title")
        }
        var info = ProjectInfo()
        // #1022: the title is `<project> - <view>` with the view in Logic's UI language, and this
        // record is the name every consumer sees — the audit, the health snapshot, and the `prj_`
        // descriptor. The project's own name is what they are asking for.
        info.name = projectName(fromWindowTitle: title)
        info.lastUpdated = Date()
        return encodeResult(info)
    }

    // MARK: - Markers

    // Only the channel that read these live objects may authorize a subsequent edit.
    struct TempoGeneration {
        let id = UUID().uuidString
        let arrange: AXUIElement
        let list: AXUIElement
        let expires: ContinuousClock.Instant

        func holds(_ project: AXUIElement, _ window: AXUIElement) -> Bool {
            .now < expires && CFEqual(arrange, project) && CFEqual(list, window)
        }
    }

    struct TempoMapObservation: Codable, Sendable {
        let generation: String
        let projectFilePath: String
        let snapshot: TempoMapAX.Snapshot
    }

    /// Hold the same Arrange document and Tempo List for the resource or a confirmed edit.
    /// Neither operation opens a window or acquires a cached/default tempo.
    static func accessTempoMap(
        runtime: AXLogicProElements.Runtime,
        retained: inout TempoGeneration?,
        edit: TempoMapAX.Edit?,
        permittingRead: () -> Bool = { !Task.isCancelled }
    ) -> ChannelResult {
        func refused(_ hint: String, reason: String, candidates: Int? = nil) -> ChannelResult {
            var extras: [String: Any] = ["operation": edit == nil ? "project.get_tempo_map" : "project.set_tempo_event", "source": "unavailable",
                    "verified": false, "readable": false, "complete": false, "coverage": "unavailable",
                    "reason": reason, "data": NSNull(), "write_attempted": false]
            if let candidates { extras["candidate_count"] = candidates }
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: hint, extras: extras))
        }
        guard permittingRead(), let pid = runtime.logicProPID(),
              let app = AXLogicProElements.appRoot(runtime: runtime),
              case .found(let arrange) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              let title = AXHelpers.getTitle(arrange, runtime: runtime.ax),
              isCreatedProjectWindowTitle(title),
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(arrange, runtime: runtime),
              let url = URL(string: document), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              !url.path.isEmpty else {
            return refused("The current Arrange window and its project document could not be held.",
                reason: "project_identity_unobserved")
        }
        func primaryWindowIsHeld(_ chosen: AXUIElement) -> Bool {
            guard permittingRead(), runtime.logicProPID() == pid,
                  let currentApp = AXLogicProElements.appRoot(runtime: runtime), CFEqual(app, currentApp),
                  case .success(.some(let windows)) = AXHelpers.getAttributeResult(app,
                      kAXWindowsAttribute as String, runtime: runtime.ax) as Result<[AXUIElement]?, AXHelpers.AXStatusError>,
                  windows.filter({ CFEqual($0, arrange) }).count == 1,
                  windows.filter({ CFEqual($0, chosen) }).count == 1,
                  case .found(let currentArrange) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                  CFEqual(arrange, currentArrange),
                  AXHelpers.getTitle(arrange, runtime: runtime.ax)?.utf8.elementsEqual(title.utf8) == true,
                  case .success(.some(let currentDocument)) = AXLogicProElements.projectPickerDocumentRead(arrange, runtime: runtime),
                  currentDocument.utf8.elementsEqual(document.utf8), permittingRead() else { return false }
            return true
        }
        func windowIsHeld(_ chosen: AXUIElement) -> Bool {
            guard primaryWindowIsHeld(chosen),
                  case .success(.some(let chosenDocument)) = AXLogicProElements.projectPickerDocumentRead(chosen, runtime: runtime),
                  chosenDocument.utf8.elementsEqual(document.utf8),
                  primaryWindowIsHeld(chosen) else { return false }
            return true
        }
        do {
            if let edit {
                guard url.path.utf8.elementsEqual(edit.path.utf8), !Task.isCancelled else {
                    return refused("The requested project is no longer current.", reason: "project_changed")
                }
                guard let lease = retained, lease.id == edit.generation else {
                    return refused("Read logic://tempo/map again.", reason: "stale_generation")
                }
                return try TempoMapAX.apply(edit, runtime: runtime, holding: { chosen in
                    windowIsHeld(chosen) && lease.holds(arrange, chosen)
                })
            }
            var selected: AXUIElement?
            let snapshot = try TempoMapAX.readOpenTempoList(runtime: runtime, permittingWindow: { chosen in
                selected = chosen
                return windowIsHeld(chosen)
            })
            guard let selected else { throw TempoMapAX.ReadRefusal.tempoListWindowUnavailable }
            let lease = TempoGeneration(arrange: arrange, list: selected, expires: .now.advanced(by: .seconds(60)))
            retained = lease
            return encodeResult(TempoMapObservation(generation: lease.id, projectFilePath: url.path, snapshot: snapshot))
        } catch TempoMapAX.ReadRefusal.windowDiscoveryFailed(let count, let census) where count > 1 {
            return refused(TempoMapAX.ReadRefusal.windowDiscoveryFailed(candidates: count, census: census).description,
                reason: "tempo_list_ambiguous", candidates: count)
        } catch {
            return refused(String(describing: error), reason: "tempo_list_read_unavailable")
        }
    }

    /// v3.1.9 (Issue #8) — Logic 12.2 marker subtree path.
    ///
    /// Single delegating wrapper around `AXLogicProElements.enumerateMarkers`
    /// (when the arrangement area exists) or its in-window scrape helper
    /// (when 12.2 has dropped the arrangement-area identifier). Pre-v3.1.9
    /// this function did its own copy of the marker-list-window strategy
    /// AND then called `enumerateMarkers(in:)` which redundantly retried
    /// the same lookup.
    /// v3.1.9-final puts strategy ordering in `enumerateMarkers` and uses
    /// the in-window helper directly only when there is no arrangement
    /// area to pass.
    ///
    /// Behaviour matrix:
    ///
    /// | arrange area | marker list window | strategy |
    /// |--------------|--------------------|----------|
    /// | non-nil      | open / closed      | `enumerateMarkers(in: area)` runs all 3 strategies |
    static func defaultGetMarkers(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        func unverifiedMarkerListResult() -> ChannelResult {
            .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "An open Marker List could not be bound to the active project.",
                extras: [
                    "reason": "marker_list_identity_unverified",
                    "operation": "nav.get_markers",
                    "failure_stage": "marker_list_identity_unverified",
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                    "write_attempted": false,
                    "safe_to_retry": false,
                ]
            ))
        }

        if let listWindow = AXLogicProElements.settledMarkerListWindow(runtime: runtime) {
            switch AXLogicProElements.settledMarkerListInventory(from: listWindow, runtime: runtime.ax) {
            case .success(let inventory):
                return encodeResult(inventory.markers)
            case .failure(let failure):
                return .error(HonestContract.encodeStateC(
                    error: .readbackUnavailable,
                    hint: failure.unreadRows.isEmpty
                        ? "Marker List rows could not be read."
                        : "The Marker List is longer than its window and the rows out of view could not be read. "
                            + "Make the window taller, or use logic_navigate capture_markers.",
                    extras: [
                        "reason": "marker_list_rows_unreadable",
                        "marker_read_failure_site": failure.site.rawValue,
                        "marker_read_status": failure.status.diagnosticLabel,
                    ].merging(failure.unreadRowExtras) { _, new in new }
                ))
            }
        }
        if AXLogicProElements.hasUnverifiedMarkerListWindow(runtime: runtime) {
            return unverifiedMarkerListResult()
        }
        if let area = AXLogicProElements.getArrangementArea(runtime: runtime) {
            let legacyMarkers = AXLogicProElements.enumerateMarkers(in: area, runtime: runtime)
            if !legacyMarkers.isEmpty {
                return encodeResult(legacyMarkers)
            }
        }
        if AXLogicProElements.hasUnverifiedMarkerListWindow(runtime: runtime) {
            return unverifiedMarkerListResult()
        }
        return .error(HonestContract.encodeStateC(
            error: .elementNotFound,
            hint: "Marker rows are unavailable to this passive read. Use logic_navigate capture_markers for bounded automatic acquisition and restoration.",
            extras: [
                "reason": "marker_list_not_open",
                "operation": "nav.get_markers",
                "failure_stage": "marker_list_not_open_for_passive_read",
                "automated_alternative": "logic_navigate.capture_markers",
                "automatic_attempts_exhausted": true,
                "terminal": true,
                "terminal_scope": "mcp_request_only",
                "human_intervention_required": false,
                "human_intervention_requests": 0,
                "human_dependent_transitions": 0,
                "write_attempted": false,
                "safe_to_retry": false,
            ]
        ))
    }

}
