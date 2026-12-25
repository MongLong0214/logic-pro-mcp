import ApplicationServices
import AppKit
import Foundation

/// MIDI file import surface (midi.import_file): AX menu navigation and imported-region readback.
extension AccessibilityChannel {
    /// The import drives System Events a moment later. That helper quits by itself after a while, and macOS
    /// answers nothing about the permission of an app that is not running. Read as a refusal, it told a user
    /// with the permission that it was missing (2026-12-25). The permission check itself stays passive
    /// (r-ea3e6a382310); this command starts the helper it needs and asks again. A real refusal is final at once.
    static func systemEventsReadyForImport(
        state: () -> PermissionChecker.CheckState = { PermissionChecker.checkSystemEventsAutomationState() },
        launch: () -> Void = {
            _ = BoundedProcessRunner.run(executable: "/usr/bin/open", arguments: ["-g", "-j", "-b", "com.apple.systemevents"], timeout: 5)
        },
        pause: () -> Void = { usleep(200_000) }
    ) -> Bool {
        var now = state()
        guard now == .notVerifiable else { return now.isGranted }
        launch()
        for _ in 0..<10 where now == .notVerifiable {
            pause()
            now = state()
        }
        return now.isGranted
    }

    // MARK: - MIDI file import

    /// Pure classifier: given the track-header names observed AFTER an import and
    /// the count BEFORE, return the newly-created lane names that are GM Device /
    /// external-MIDI (i.e. silent-on-bounce) lanes. Deterministic + unit-testable
    /// without live AX. Only the *new* lanes (suffix beyond `beforeCount`) are
    /// inspected so a pre-existing GM Device track never poisons a clean import.
    static func gmDeviceLanesAmongNewTracks(
        names: [String],
        beforeCount: Int
    ) -> [String] {
        guard beforeCount >= 0, names.count > beforeCount else { return [] }
        let newLanes = names.suffix(from: min(beforeCount, names.count))
        return newLanes.filter(AXLocalePolicy.isExternalMIDILane)
    }

    enum MIDIImportRegionReadback {
        /// The regions read, and whether that read covered the WHOLE arrangement.
        ///
        /// The completeness travelled with the enumeration all along and was dropped at this call
        /// site — which is why an import that worked, on a project larger than the viewport, was
        /// reported as a definite failure (#576). It is carried now.
        case success([RegionInfo], complete: Bool)
        case failure(String)

        var regions: [RegionInfo]? {
            if case .success(let regions, _) = self { return regions }
            return nil
        }

        var isComplete: Bool {
            if case .success(_, let complete) = self { return complete }
            return false
        }
    }

    // Count limits also bound injected, zero-delay polls. Charge AX work to the same clock.
    struct ImportPollBudget {
        let end: ContinuousClock.Instant

        init(_ duration: Duration) {
            let limit = ContinuousClock.now + duration
            end = min(limit, OperationTraceContext.current?.deadline ?? limit)
        }

        func allows(_ delay: Duration = .zero) -> Bool {
            !Task.isCancelled && OperationTraceContext.current?.cancellationRequested() != true
                && ContinuousClock.now + delay < end
        }
    }

    static func pollImportedTrackCount(
        before: Int, read: @Sendable () -> Int, settle: @Sendable () async -> Void
    ) async -> Int? {
        let budget = ImportPollBudget(.seconds(2))
        var last: Int?
        for attempt in 0...5 {
            guard budget.allows() else { break }
            let count = read()
            guard !AXHelpers.requestDeadlineReached else { return nil }
            last = count
            if count > before || attempt == 5 || !budget.allows(.milliseconds(100)) { break }
            await settle()
        }
        return last
    }

    static func defaultMIDIImportRegionInfos(
        runtime: AXLogicProElements.Runtime
    ) -> MIDIImportRegionReadback {
        // Logic can expose the imported layout items beyond the window bounds. Keep them
        // on both sides of the delta without claiming that an incomplete inventory is complete.
        let inventory = AXHelpers.deadlineSearch {
            enumerateRegionItems(runtime: runtime.stopping(when: { AXHelpers.walkStopped }),
                                 keepingOutOfView: true)
        }
        switch inventory {
        case .success(let result):
            let complete = result.coversWholeArrangement && result.layoutItemsWithUnreadableHelp == 0
            return .success(result.regions.map { $0.info }, complete: complete)
        case .failure(let error):
            return .failure(error.message)
        }
    }

    private static func midiImportRegionKey(_ region: RegionInfo) -> String {
        [
            region.name,
            String(region.trackIndex),
            String(region.startBar),
            String(region.endBar),
            region.kind,
        ].joined(separator: "|")
    }

    private static func midiImportRegionFields(_ region: RegionInfo) -> [String: Any] {
        var fields: [String: Any] = [
            "name": region.name,
            "track_index": region.trackIndex,
            "start_bar": region.startBar,
            "end_bar": region.endBar,
            "kind": region.kind,
        ]
        if let rawHelp = region.rawHelp, !rawHelp.isEmpty {
            fields["raw_help"] = rawHelp
        }
        return fields
    }

    private static func newMIDIRegionsForImport(
        afterRegions: [RegionInfo],
        beforeRegionKeys: Set<String>?,
        beforeCount: Int,
        afterCount: Int
    ) -> [RegionInfo] {
        afterRegions.filter { region in
            (region.kind.lowercased() == "midi"
                || (region.kind == "unknown" && beforeCount >= 0 && region.startBar > 0
                    && region.endBar >= region.startBar && beforeRegionKeys != nil))
                && region.trackIndex >= beforeCount
                && region.trackIndex < afterCount
                && beforeRegionKeys?.contains(midiImportRegionKey(region)) != true
        }
    }

    private static func addedMIDIRegionsForImport(
        afterRegions: [RegionInfo],
        beforeRegionKeys: Set<String>?
    ) -> [RegionInfo] {
        guard let beforeRegionKeys else { return [] }
        return afterRegions.filter { region in
            region.kind.lowercased() == "midi"
                && !beforeRegionKeys.contains(midiImportRegionKey(region))
        }
    }

    private static func normalizedAppleScriptPayload(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = object["result"] as? String else {
            return trimmed
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Import a .mid file via Logic Pro's File → Import → MIDI File menu.
    /// Always creates a new MIDI track (Logic Pro's built-in behavior, OQ-3 confirmed).
    /// Uses osascript to coordinate the menu click, path-entry keystroke, and dialog dismissals.
    ///
    /// v3.6.x hardening (#140): the AppleScript no longer relies on a fixed
    /// `delay 1.5` to assume the file-open sheet appeared. It POLLS (up to ~5s)
    /// for the sheet to exist before issuing the path keystroke, and reports
    /// `FILEOPEN_SEEN` / `TEMPO_SEEN` flags plus a `DIALOG_NOT_FOUND` sentinel so
    /// an occluded-session miss (no sheet ever appeared) is distinguishable from
    /// a real import that created no track. The track-count delta is read with a
    /// bounded poll on the Swift side, not a single settle.
    ///
    /// v3.6.x audibility (#128): on the otherwise-State-A path, the created lane
    /// names are read back; if any new lane is a GM Device / external-MIDI synth
    /// lane the result is DOWNGRADED to State B `imported_as_gm_device` with a
    /// hint, because such lanes route to a General MIDI device and may bounce
    /// silent — a count delta alone must never be claimed audible-verified.
    static func defaultImportMIDIFile(
        systemEventsAuthorized: @Sendable () -> Bool = { systemEventsReadyForImport() },
        path: String,
        runtime: AXLogicProElements.Runtime = .production,
        executeScript: @escaping @Sendable (String) async -> ChannelResult = {
            await AppleScriptChannel.executeAppleScript($0, timeout: ServerConfig.midiImportAppleScriptTimeout)
        },
        trackCount: (@Sendable () -> Int)? = nil,
        trackNames: (@Sendable () -> [String])? = nil,
        regionInfos: (@Sendable () -> MIDIImportRegionReadback)? = nil,
        deltaPoll: @escaping @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 100_000_000) }
    ) async -> ChannelResult {
        guard FileManager.default.fileExists(atPath: path) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "midi.import_file: file not found",
                extras: ["requested": path]
            ))
        }
        // #188: the import below drives `tell application "System Events"`, a
        // distinct Automation TCC target from Logic Pro. If it is not authorized,
        // fail closed with a typed permission error BEFORE the mutation instead of
        // aborting mid-import with a bare Apple Events denial (health/permissions
        // could otherwise look green on the Logic-Pro automation line alone).
        guard systemEventsAuthorized() else {
            return .error(HonestContract.encodeStateC(
                error: .systemEventsAutomationDenied,
                hint: AppleScriptErrorClassifier.systemEventsAutomationDeniedHint,
                extras: AppleScriptErrorClassifier.systemEventsAutomationTerminalExtras([
                    "permission": "automation_system_events",
                    "failure_stage": "preflight_system_events_permission",
                    "write_attempted": false,
                ])
            ))
        }
        let readTrackCount: @Sendable () -> Int = trackCount ?? {
            AXHelpers.deadlineSearch { AXLogicProElements.allTrackHeaders(runtime: runtime).count }
        }
        let readTrackNames = trackNames ?? {
            AXLogicProElements.allTrackHeaders(runtime: runtime).enumerated().map { index, header in
                AXValueExtractors.extractTrackState(from: header, index: index, runtime: runtime.ax).name
            }
        }
        let readRegionInfos = regionInfos ?? {
            defaultMIDIImportRegionInfos(runtime: runtime)
        }
        // Keep the native members from the existing before-count read. A count
        // increase alone cannot tell an append from a track inserted in the middle.
        let beforeHeaders = trackCount == nil
            ? AXHelpers.deadlineSearch { AXLogicProElements.allTrackHeaders(runtime: runtime) } : nil
        let beforeCount = beforeHeaders?.count ?? readTrackCount()
        let beforeRegionRead = readRegionInfos()
        let beforeRegions: [RegionInfo]?
        let beforeRegionError: String?
        switch beforeRegionRead {
        case .success(let regions, _):
            beforeRegions = regions
            beforeRegionError = nil
        case .failure(let error):
            beforeRegions = nil
            beforeRegionError = error
        }
        let beforeRegionKeys = beforeRegions.map { Set($0.map(midiImportRegionKey)) }
        let escapedPath = path.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        // Poll the file-open sheet into existence (mirrors the
        // `waitForControlBarCheckboxValue` / goto_position "first window whose
        // name is" pattern) instead of blindly sleeping 1.5s. ~5s budget at
        // 250ms granularity = 20 attempts. A sheet on a Logic process is a
        // `window whose subrole is "AXSheet"` (file chooser) — fall back to the
        // standard window if no sheet subrole is exposed on this build.
        let logicProAppleScript = LogicProTarget.appleScriptTarget()
        // #519: bar/item/leaf names come from AXLocalePolicy's LabelSets (File/Import/MIDI
        // File…) instead of a hard-coded EN/KO literal pair — see AppleScriptMenuResolution.
        let importMenuBarResolution = AppleScriptMenuResolution.menuBarItem(
            AXLocalePolicy.fileMenuBar,
            variableName: "importBarName",
            notFoundError: "IMPORT_MENU_BAR_NOT_FOUND"
        )
        let importMenuItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.importMenuItem,
            under: "menu bar item importBarName of menu bar 1",
            variableName: "importItemName",
            notFoundError: "IMPORT_MENU_ITEM_NOT_FOUND"
        )
        let midiFileMenuItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.midiFileMenuItem,
            under: "menu item importItemName of menu 1 of menu bar item importBarName of menu bar 1",
            variableName: "midiFileItemName",
            notFoundError: "MIDI_FILE_MENU_ITEM_NOT_FOUND"
        )
        // The import panel's own title, rendered from `AXLocalePolicy.midiImportPanelTitle` rather
        // than written in. It was `name is not "Import" and name is not "가져오기"`, and on a German
        // Logic — whose panel is `Importieren` — that test is true of the panel itself, so the still-
        // open import panel was taken for the tempo alert and dismissed as one (#876).
        // `exists a window with one of the panel's measured titles`, rendered the same way.
        // The tempo alert, identified POSITIVELY by its own question text rather than by not being
        // the import panel. It exposes no window name at all — measured on a German Logic, where the
        // negative rule matched the import panel itself until that panel's title was measured.
        let tempoAlertPhrases = AXLocalePolicy.midiImportTempoAlertText.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "\"\($0)\"" }
            .joined(separator: ", ")
        let tempoDeclineButtonNames = AXLocalePolicy.midiImportDeclineTempoButton.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "\"\($0)\"" }
            .joined(separator: ", ")

        let importPanelTitleExists = AXLocalePolicy.midiImportPanelTitle.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "(exists (first window whose name is \"\($0)\"))" }
            .joined(separator: " or ")
        // The panel itself, for the branch that reaches inside it.
        // `name is in {…}` rather than a chain of `name is … or name is …`: AppleScript's `whose`
        // filter does not bracket a bare `or` chain the way the reading suggests, and the chained
        // form found nothing on a German Logic while the list form finds the same window.
        let importPanelWindowPredicate = AXLocalePolicy.midiImportPanelTitle.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "\"\($0)\"" }
            .joined(separator: ", ")
        // The commit button is a SEPARATE label set from the panel title, because Logic does not
        // spell them the same way in every locale — a button rendered from the title's labels
        // would press whatever happened to be there.
        let importCommitButtonNames = AXLocalePolicy.midiImportCommitButton.labels
            .filter { !$0.contains("\"") && !$0.contains("\\") }
            .map { "\"\($0)\"" }
            .joined(separator: ", ")

        let script = """
        on currentImportChooser()
            tell application "System Events"
                tell \(logicProAppleScript.systemEventsProcessTarget)
                    try
                        if not frontmost then return missing value
                        set chooser to window 1
                        set standalone to false
                        try
                            set standalone to ((value of attribute "AXIdentifier" of chooser) is "open-panel")
                        end try
                        if not standalone then set chooser to sheet 1 of window 1
                        if (value of attribute "AXIdentifier" of chooser) is "open-panel" and (name of chooser) is in {\(importPanelWindowPredicate)} then return chooser
                    end try
                end tell
            end tell
            return missing value
        end currentImportChooser

        on importMIDI()
            \(logicProAppleScript.activateByBundleID)
            delay 0.3
            tell application "System Events"
                tell \(logicProAppleScript.systemEventsProcessTarget)
                    if \(importPanelTitleExists) then return "MENU_ERROR: an Import panel was already open"
                    try
                        \(importMenuBarResolution)
                        \(importMenuItemResolution)
                        \(midiFileMenuItemResolution)
                        click menu item midiFileItemName of menu 1 of menu item importItemName of menu 1 of menu bar item importBarName of menu bar 1
                    on error errMsg
                        return "MENU_ERROR: " & errMsg
                    end try
                end tell
                -- Poll for the file-open sheet to actually exist before typing the path. The Open
                -- panel attaches as a sheet (AXSheet) on the front window; some builds expose it
                -- as a standalone window with a chooser-style name instead.
                --
                -- A wall-clock budget from `ServerConfig`, not 20 turns of 250ms: the cost of one
                -- turn is a window walk, and Logic sets that price, so a turn count buys a
                -- different amount of waiting on a busy machine than on an idle one.
                set fileOpenDeadline to (current date) + \(Int(ServerConfig.midiImportFileOpenSheetBudget))
                set fileOpenSeen to false
                repeat while (current date) < fileOpenDeadline
                    if (my currentImportChooser()) is not missing value then set fileOpenSeen to true
                    if fileOpenSeen then exit repeat
                    delay 0.25
                end repeat
                if fileOpenSeen is false then
                    return "DIALOG_NOT_FOUND: file-open sheet did not appear"
                end if
                delay 0.2
                -- Open the "Go to the folder" field, then SET its value directly.
                -- Typing the path char-by-char proved unreliable (the field kept
                -- only the leading "/" because the second keystroke did not land
                -- in the freshly-opened sheet), which left the open panel stuck
                -- and stacked dialogs on the next call. Poll the field into
                -- existence across both window topologies Logic exposes
                -- (sheet-on-window-1 vs standalone AXDialog) and assign AXValue.
                tell \(logicProAppleScript.systemEventsProcessTarget) to set frontmost to true
                delay 0.15
                set slashDlg to my currentImportChooser()
                if slashDlg is missing value then return "IMPORT_PANEL_CHANGED: Import is no longer in front"
                if (count of sheets of slashDlg) is not 0 then return "IMPORT_PANEL_CHANGED: unexpected sheet on Import"
                keystroke "/"
                delay 0.4
                -- Same reasoning as the sheet above: a wall-clock budget, because the cost of one
                -- turn here is a window walk whose price Logic sets.
                set goToDeadline to (current date) + \(Int(ServerConfig.midiImportPathAcceptBudget))
                set goToSet to false
                set lastSlashAt to (current date)
                repeat while (current date) < goToDeadline
                    tell \(logicProAppleScript.systemEventsProcessTarget)
                        -- A "/" sent while the panel is still loading is dropped (measured on an
                        -- Intel Mac, Logic 12.4 / macOS 15.7: the Go-to sheet never opened and the
                        -- whole budget ran out). Re-send it, but only while the panel has no sheet,
                        -- so a retry can never type into an already-open path field.
                        if ((current date) - lastSlashAt) >= 1 then
                            try
                                set slashDlg to my currentImportChooser()
                                if slashDlg is not missing value and (count of sheets of slashDlg) is 0 then
                                    keystroke "/"
                                    set lastSlashAt to (current date)
                                    delay 0.4
                                end if
                            end try
                        end if
                        -- Only accept the assignment once the field actually
                        -- READS BACK our path, so a race that targets the wrong
                        -- early text field cannot exit the loop prematurely.
                        try
                            set goDlg to my currentImportChooser()
                            if goDlg is missing value or (count of sheets of goDlg) is not 1 then error "NO_IMPORT_PANEL"
                            set pathBox to text field 1 of sheet 1 of goDlg
                            if (value of attribute "AXIdentifier" of pathBox) is not "PathTextField" then error "NO_PATH_FIELD"
                            set value of pathBox to "\(escapedPath)"
                            if (value of pathBox) is "\(escapedPath)" then set goToSet to true
                        end try
                    end tell
                    if goToSet then exit repeat
                    delay 0.15
                end repeat
                if goToSet is false then
                    return "DIALOG_NOT_FOUND: go-to-folder field did not accept the path"
                end if
                delay 0.3
                tell \(logicProAppleScript.systemEventsProcessTarget) to set frontmost to true
                delay 0.15
                set goDlg to my currentImportChooser()
                if goDlg is missing value then return "IMPORT_PANEL_CHANGED: Import is no longer in front"
                set pathBox to text field 1 of sheet 1 of goDlg
                if (value of attribute "AXIdentifier" of pathBox) is not "PathTextField" or (value of pathBox) is not "\(escapedPath)" then return "IMPORT_PANEL_CHANGED: import path changed"
                keystroke return
                -- Navigating to + selecting the file can take >1s, so poll the
                -- Import button into an ENABLED state before clicking rather than
                -- racing a fixed delay (clicking too early imports nothing and
                -- leaves the panel open).
                --
                -- #594: this was 20 x 200ms, and four seconds is enough for a WARM Open panel and
                -- not for the first one in a freshly created document. Measured five times across
                -- two locales: every failure was the first import after `project.new`, and every
                -- retry seconds later reached State A. That is the opening move an agent makes, so
                -- the operation was failing at first contact and succeeding for anyone who ignored
                -- its error.
                --
                -- The loop records WHAT IT SAW rather than only whether it clicked, so a timeout
                -- can say which of "no panel", "panel but no button" and "button never enabled"
                -- actually happened.
                --
                -- A WALL-CLOCK budget, not a count of turns. `repeat 60 times` was really "60
                -- delays plus 60 walks of the window list", and the walk's cost is Logic's.
                --
                -- This wait is NOT what made the cold-launch imports fail; raising it only moved
                -- the failure to the stage in front of it. The cause was the staged file's home —
                -- see `SMFWriter.importStagingRoot()`. What this wait must still survive is an
                -- open panel that is legitimately slow, and it comes from `ServerConfig` beside
                -- the script bound it has to stay under, because a stage that outlasts its script
                -- is killed with the script and reports nothing about where Logic stalled.
                set importClicked to false
                set sawPanel to false
                set sawButton to false
                set importButtonDeadline to (current date) + \(Int(ServerConfig.midiImportButtonEnableBudget))
                repeat while (current date) < importButtonDeadline
                    tell \(logicProAppleScript.systemEventsProcessTarget)
                        try
                            set importDlg to my currentImportChooser()
                            if importDlg is missing value then error "NO_IMPORT_PANEL"
                            set sawPanel to true
                            -- Same treatment as the window above: walk the buttons and compare the
                            -- name, rather than asking `whose` to filter them. Measured on a German
                            -- Logic where the panel is `Importieren` and its buttons are
                            -- `Abbrechen` and `Importieren`: the filter form found the panel and
                            -- then reported no button, while reading the same list by hand finds it.
                            set ib to missing value
                            repeat with candidateButton in (every button of UI element 1 of importDlg)
                                if (name of candidateButton) is in {\(importCommitButtonNames)} then
                                    set ib to candidateButton
                                    exit repeat
                                end if
                            end repeat
                            if ib is missing value then error "NO_IMPORT_BUTTON"
                            set sawButton to true
                            if (count of sheets of importDlg) is 0 and (value of attribute "AXIdentifier" of ib) is "OKButton" and (enabled of ib) then
                                click ib
                                set importClicked to true
                            end if
                        end try
                        if importClicked is false then
                            try
                                -- The compatibility traversal must use the same localized
                                -- names as the primary walk, not an English-only second path.
                                set importDlg to my currentImportChooser()
                                if importDlg is missing value then error "NO_IMPORT_PANEL"
                                set sawPanel to true
                                set ib to missing value
                                -- Measured on Logic 12.4 / macOS 15.7: Cancel and Import are direct
                                -- children of the panel, and UI element 1 is an AXSplitGroup with no
                                -- buttons, so the primary walk above finds nothing there.
                                repeat with fallbackButton in (every button of importDlg)
                                    if (name of fallbackButton) is in {\(importCommitButtonNames)} then
                                        set ib to fallbackButton
                                        exit repeat
                                    end if
                                end repeat
                                if ib is missing value then error "NO_IMPORT_BUTTON"
                                set sawButton to true
                                if (count of sheets of importDlg) is 0 and (value of attribute "AXIdentifier" of ib) is "OKButton" and (enabled of ib) then
                                    click ib
                                    set importClicked to true
                                end if
                            end try
                        end if
                    end tell
                    if importClicked then exit repeat
                    delay 0.2
                end repeat
                if importClicked is false then
                    -- The caller closes the newly witnessed panel and its sheet by identity.
                    -- #594: report the observation, not an inference. The old message asserted
                    -- "(file not selected)" — a cause this code never checked, inferred from the
                    -- button not enabling. A caller told a cause that was never measured cannot tell
                    -- a slow panel from a wrong path, and this operation's whole contract is that it
                    -- does not state what it did not observe.
                    if sawPanel is false then
                        return "IMPORT_BTN_ERROR: the Import panel never appeared after the path was accepted"
                    else if sawButton is false then
                        return "IMPORT_BTN_ERROR: the Import panel appeared but exposed no Import button"
                    else
                        return "IMPORT_BTN_ERROR: the Import button stayed disabled for the whole wait after the path was accepted"
                    end if
                end if
                -- Probe for the tempo alert before dismissing, rather than a fixed delay. This
                -- budget is deliberately the short one: unlike the stages above it is paid by
                -- every successful import that has NO tempo alert, so lengthening it would slow
                -- the common path to make a rare one more patient.
                set tempoDeadline to (current date) + \(Int(ServerConfig.midiImportTempoProbeBudget))
                set tempoSeen to false
                repeat while (current date) < tempoDeadline
                    tell \(logicProAppleScript.systemEventsProcessTarget)
                        try
                            repeat with candidateDialog in (every window whose subrole is "AXDialog")
                                repeat with phrase in {\(tempoAlertPhrases)}
                                    repeat with alertText in (every static text of candidateDialog)
                                        if (value of alertText) contains (phrase as string) then
                                            set tempoSeen to true
                                        end if
                                    end repeat
                                end repeat
                            end repeat
                        end try
                    end tell
                    if tempoSeen then exit repeat
                    delay 0.2
                end repeat
                if tempoSeen then
                    tell \(logicProAppleScript.systemEventsProcessTarget)
                        try
                            set tempoDlg to missing value
                            repeat with candidateDialog in (every window whose subrole is "AXDialog")
                                repeat with phrase in {\(tempoAlertPhrases)}
                                    repeat with alertText in (every static text of candidateDialog)
                                        if (value of alertText) contains (phrase as string) then
                                            set tempoDlg to candidateDialog
                                        end if
                                    end repeat
                                end repeat
                            end repeat
                            if tempoDlg is not missing value then
                                repeat with candidateButton in (every button of tempoDlg)
                                    if (name of candidateButton) is in {\(tempoDeclineButtonNames)} then
                                        click candidateButton
                                        exit repeat
                                    end if
                                end repeat
                            end if
                        end try
                    end tell
                end if
                if tempoSeen then
                    return "OK TEMPO_SEEN"
                end if
            end tell
            return "OK"
        end importMIDI
        return importMIDI()
        """
        // #1551: this reservation and the server timeout choose one winner
        // under the same lock. If the timeout already replied, neither this
        // script nor any later record_sequence write may begin. If the boundary
        // wins first, the timeout response can truthfully warn that Logic may
        // still materialize the imported track and region.
        guard OperationTraceContext.claimDeadlineEffect(
            "midi_import_script",
            rejectTaskCancellationWithoutContext: true
        ) else {
            return .error(HonestContract.encodeStateC(
                error: .cancelled,
                hint: "midi.import_file stopped before the import script because the request deadline or cancellation won the write boundary.",
                extras: [
                    "failure_stage": "before_import_script",
                    "write_attempted": false,
                    "import_started": false,
                    "safe_to_retry": true,
                ]
            ))
        }
        // #452: the only measurement of the segment the osascript bound governs.
        // The clock brackets the call rather than the executor, so it observes
        // whatever actually ran — wrapping the injected closure instead would
        // measure the wrapper and prove nothing about production. Recorded on
        // every outcome, including timeout, because a segment that hit its bound
        // is exactly the one an operator needs the number for.
        let segmentStart = ContinuousClock.now
        let result = await executeScript(script)
        await OperationTraceContext.record(
            .scriptSegmentCompleted,
            attributes: ["applescript_duration_ms": elapsedMilliseconds(since: segmentStart)]
        )
        switch result {
        case .success(let output):
            let scriptOutput = normalizedAppleScriptPayload(output)
            if scriptOutput.hasPrefix("MENU_ERROR") || scriptOutput.hasPrefix("IMPORT_BTN_ERROR") {
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: "midi.import_file menu/button click failed: \(scriptOutput)",
                    extras: [
                        "requested": path,
                        "track_count_before": beforeCount,
                        "file_open_dialog_seen": false,
                        "tempo_dialog_seen": false,
                    ]
                ))
            }
            if scriptOutput.hasPrefix("IMPORT_PANEL_CHANGED") {
                return .error(HonestContract.encodeStateC(
                    error: .dialogNotFound,
                    hint: "midi.import_file stopped before confirming the path. \(scriptOutput)",
                    extras: ["requested": path, "track_count_before": beforeCount,
                             "file_open_dialog_seen": true, "tempo_dialog_seen": false]
                ))
            }
            if scriptOutput.hasPrefix("DIALOG_NOT_FOUND") {
                return .error(HonestContract.encodeStateC(
                    error: .dialogNotFound,
                    hint: "midi.import_file: \(scriptOutput). The File → Import → MIDI File open sheet never appeared (likely an occluded or unhealthy Logic session). No path keystroke was issued.",
                    extras: [
                        "requested": path,
                        "track_count_before": beforeCount,
                        "missing_element": "file_open_sheet",
                        "file_open_dialog_seen": false,
                        "tempo_dialog_seen": false,
                    ]
                ))
            }
            let fileOpenSeen = true
            let tempoSeen = scriptOutput.contains("TEMPO_SEEN")
            // Read-back via track-count delta. Logic always creates a new track
            // for MIDI import (OQ-3 confirmed). Bounded poll (5 x 100ms) for the
            // AX tree to reflect the new header, rather than a single settle.
            guard let afterCount = await pollImportedTrackCount(
                before: beforeCount, read: readTrackCount, settle: deltaPoll
            ) else {
                return .error(HonestContract.encodeStateC(
                    error: .readbackUnavailable,
                    hint: "The request ended after the import script but before track verification.",
                    extras: ["write_attempted": true, "safe_to_retry": false, "track_count_before": beforeCount]
                ))
            }
            var extras: [String: Any] = [
                "requested": path,
                "track_count_before": beforeCount,
                "track_count_after": afterCount,
                "observed_delta": afterCount - beforeCount,
                "via": "ax_menu_import",
                "file_open_dialog_seen": fileOpenSeen,
                "tempo_dialog_seen": tempoSeen,
            ]
            if let beforeRegions {
                extras["region_count_before"] = beforeRegions.count
            }
            if let beforeRegionError {
                extras["region_readback_before_error"] = beforeRegionError
            }
            var afterRegions: [RegionInfo]?
            var afterRegionError: String?
            var importedRegions: [RegionInfo] = []
            var afterReadbackComplete = false
            var witnessedAllLanes = false
            let inventory = ImportPollBudget(.seconds(3))
            regionPoll: for attempt in 0..<10 {
                guard inventory.allows() else { break }
                switch readRegionInfos() {
                case .success(let regions, let complete):
                    var candidates = newMIDIRegionsForImport(
                        afterRegions: regions, beforeRegionKeys: beforeRegionKeys,
                        beforeCount: beforeCount, afterCount: afterCount
                    )
                    if let beforeHeaders, candidates.contains(where: { $0.kind == "unknown" }) {
                        let current = AXLogicProElements.allTrackHeaders(runtime: runtime)
                        let appended = !beforeHeaders.isEmpty && current.count == afterCount
                            && zip(beforeHeaders, current).allSatisfy { CFEqual($0, $1) }
                            && current.dropFirst(beforeCount).allSatisfy { added in
                                !beforeHeaders.contains { CFEqual($0, added) }
                            }
                        if !appended { candidates.removeAll { $0.kind == "unknown" } }
                    }
                    // Wait for both lanes of a staggered import. Never combine unrelated snapshots.
                    witnessedAllLanes = !candidates.isEmpty
                        && Set(candidates.map(\.trackIndex)).count == afterCount - beforeCount
                    if witnessedAllLanes || complete || (!afterReadbackComplete && candidates.count >= importedRegions.count) {
                        afterRegions = regions
                        afterRegionError = nil
                        afterReadbackComplete = complete
                        importedRegions = candidates
                    }
                    if witnessedAllLanes || afterCount <= beforeCount { break regionPoll }
                case .failure(let error):
                    if afterRegions == nil { afterRegionError = error }
                }
                guard attempt < 9, inventory.allows(.milliseconds(100)) else { break }
                await deltaPoll()
            }
            if let afterRegions {
                let addedRegions = addedMIDIRegionsForImport(
                    afterRegions: afterRegions, beforeRegionKeys: beforeRegionKeys
                )
                extras["region_count_after"] = afterRegions.count
                extras["new_midi_region_count"] = addedRegions.count
                extras["new_midi_regions"] = addedRegions.map(midiImportRegionFields)
                extras["imported_region_count"] = importedRegions.count
                extras["imported_regions"] = importedRegions.map(midiImportRegionFields)
                if importedRegions.contains(where: { $0.kind == "unknown" }) {
                    extras["import_evidence"] = "A new region appeared on a track created by this import. Its kind is unknown."
                }
            }
            if let afterRegionError {
                extras["region_readback_after_error"] = afterRegionError
            }
            guard afterCount > beforeCount else {
                return .error(HonestContract.encodeStateC(
                    error: .readbackMismatch,
                    hint: "midi.import_file did not create a new track",
                    extras: extras
                ))
            }
            // #128 — audibility downgrade. A count delta proves a track was
            // created, NOT that it is audible. If any NEW lane is a GM Device /
            // external-MIDI synth lane, downgrade State A → State B so a caller
            // never treats it as a verified audible arrangement.
            guard !AXHelpers.requestDeadlineReached, !Task.isCancelled,
                  OperationTraceContext.current?.cancellationRequested() != true else {
                extras["safe_to_retry"] = false
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
            }
            let names = readTrackNames()
            let gmLanes = gmDeviceLanesAmongNewTracks(names: names, beforeCount: beforeCount)
            if !gmLanes.isEmpty {
                extras["imported_lanes"] = Array(names.suffix(from: min(beforeCount, names.count)))
                extras["gm_device_lanes"] = gmLanes
                extras["audible"] = false
                extras["hint"] = "Imported SMF lanes \(gmLanes) are GM Device / external-MIDI synth lanes that route to a General MIDI device and may bounce SILENT. Assign an audible Software Instrument (e.g. create a Software Instrument track and copy the regions, or re-import onto a Software Instrument track) before relying on the bounce."
                return .success(HonestContract.encodeStateB(
                    reason: .importedAsGMDevice,
                    extras: extras
                ))
            }
            if let afterRegionError {
                return .error(HonestContract.encodeStateC(
                    error: .readbackUnavailable,
                    hint: "midi.import_file created a new track, but AX region readback was unavailable: \(afterRegionError)",
                    extras: extras
                ))
            }
            // A complete reading may show a new track without a region: the file can hold a track without notes.
            if !importedRegions.isEmpty && !witnessedAllLanes && !afterReadbackComplete {
                extras["region_readback_complete"] = afterReadbackComplete
                extras["hint"] = "Only some new tracks have confirmed MIDI regions. Do not retry the import blindly."
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
            }
            guard !importedRegions.isEmpty else {
                // A missing region proves absence only when the inventory covered the arrangement.
                guard !afterReadbackComplete else {
                    extras["region_readback_complete"] = true
                    extras["region_readback_scope"] = "whole_arrangement"
                    return .error(HonestContract.encodeStateC(
                        error: .readbackMismatch,
                        hint: "midi.import_file created a new track but did not create a verifiable "
                            + "MIDI region. The region readback covered the whole arrangement, so "
                            + "this is an absence that was looked for, not one that was out of view.",
                        extras: extras
                    ))
                }
                extras["region_readback_complete"] = false
                extras["region_readback_scope"] = AccessibilityChannel.regionReadbackScope
                extras["region_readback_limit"] = AccessibilityChannel.regionReadbackLimitReason
                // Built before the call rather than inside the dictionary literal. As one
                // expression — a five-way `+` chain with interpolation, inside a dictionary
                // literal, passed to `merging` with a trailing closure — Swift type-checks the
                // whole thing at once, and whether that finishes inside the solver's limit depends
                // on the toolchain: it compiled here and timed out for a contributor pulling main
                // cold, which blocked their build entirely (#749).
                let readbackHint = "midi.import_file created a new track, but no imported MIDI "
                    + "region could be confirmed. Logic exposed only a partial inventory, so this is not evidence "
                    + "the import produced nothing — a track outside the visible arrangement "
                    + "reads the same way. Do NOT retry blindly: the track-count delta shows "
                    + "a track was already created, and a second call would create another."
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: extras.merging(["hint": readbackHint]) { _, new in new }
                ))
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        case .error(let msg), .notSent(let msg):
            if HonestContract.stateCErrorCode(msg) == HonestContract.FailureError.systemEventsAutomationDenied.rawValue {
                return .error(msg)
            }
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "midi.import_file osascript failed: \(msg)",
                extras: [
                    "requested": path,
                    "track_count_before": beforeCount,
                    "file_open_dialog_seen": false,
                    "tempo_dialog_seen": false,
                ]
            ))
        }
    }

}
