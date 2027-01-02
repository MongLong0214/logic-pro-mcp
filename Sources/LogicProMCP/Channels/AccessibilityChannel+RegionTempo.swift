import ApplicationServices
import Foundation

extension AccessibilityChannel {
    static func tempoEntry(_ title: String) -> AXLocalePolicy.LabelSet? {
        AXLocalePolicy.regionTempoEntries.first { $0.labels.contains(title) }
    }

    // The selection is the address. Never borrow a selection or infer audio from a name.
    static func regionTempoTarget(_ scope: QuantizeScope, _ ax: AXHelpers.Runtime) throws -> AXUIElement {
        guard scope.selected.count == 1, let item = scope.selected.first,
              try selectedRegionsVisible(scope, ax) else { throw quantizeFailure("one_selected_audio_region") }
        // Italian, Portuguese and Traditional Chinese Logic publishes no help, so a region does not tell its kind
        // there. The inspector does: only an audio region has the Flex box, and nothing is set without it.
        let help = try quantizeString(item, "AXHelp", ax, stage: "region_help") ?? ""
        guard help.isEmpty || classifyRegionKind(name: "", help: help) == "audio" else {
            throw quantizeFailure("one_selected_audio_region")
        }
        return item
    }

    private struct TempoRows {
        let section: AXUIElement
        let nodes: [AXUIElement]
        let ax: AXHelpers.Runtime

        init(_ inventory: QuantizeInventory, _ ax: AXHelpers.Runtime) throws {
            let (outer, _, controls) = try regionControls(inventory.nodes, ax)
            section = outer
            self.ax = ax
            // More also occurs under Quantize. Limit the walk to General.
            let headings = try controls.indices.filter {
                try quantizeString(controls[$0], "AXRole", ax, stage: "heading") == "AXButton"
                    && AXLocalePolicy.quantizeModePopupValue.matches(
                        quantizeString(controls[$0], "AXDescription", ax, stage: "heading"))
            }
            guard headings.count == 1, let end = headings.first else { throw quantizeFailure("general_boundary") }
            nodes = try controls[..<end].flatMap { try quantizeWalk($0, ax) }
        }

        func control(_ label: AXLocalePolicy.LabelSet, role: String = "AXButton") throws -> AXUIElement {
            let matches = try nodes.filter {
                try quantizeString($0, "AXRole", ax, stage: "role") == role &&
                    label.matches(quantizeString($0, "AXDescription", ax, stage: "description"), mode: .exact)
            }
            guard matches.count == 1 else { throw quantizeFailure("region_control") }
            return matches[0]
        }

        func disclosure(_ label: AXLocalePolicy.LabelSet) throws -> (button: AXUIElement, open: Bool) {
            let button = try control(label)
            let state = try quantizeString(button, "AXValue", ax, stage: "section_state")
            if AXLocalePolicy.regionExpanded.matches(state) { return (button, true) }
            if AXLocalePolicy.regionCollapsed.matches(state) { return (button, false) }
            throw quantizeFailure("section_state")
        }

        func settings(_ scope: QuantizeScope) throws -> (target: QuantizeTarget, flex: Bool) {
            let box = try control(AXLocalePolicy.regionFlex, role: "AXCheckBox")
            let button = try control(AXLocalePolicy.regionSmartTempo)
            guard let value = try quantizeRaw(box, "AXValue", ax, stage: "flex") as? NSNumber,
                  value == 0 || value == 1,
                  let title = try quantizeString(button, "AXValue", ax, stage: "smart_tempo"),
                  !title.isEmpty else { throw quantizeFailure("region_tempo_value") }
            return (QuantizeTarget(scope: scope, section: section, group: box, value: button, grid: title), value.boolValue)
        }
    }

    // LB-241. Only the measured two-line question with its two actions authorizes a reply.
    private static func markerChoice(_ sheet: AXUIElement, deleting: Bool, ax: AXHelpers.Runtime) -> AXUIElement? {
        let texts = AXLogicProElements.dialogStaticTexts(of: sheet, runtime: ax)
        guard texts.count == 2, AXLocalePolicy.deleteManualFlexMarkers.labels.contains(texts.joined(separator: "\n")),
              case .success(let children) = AXHelpers.childrenResult(sheet, runtime: ax), children.count == 4,
              case .buttons(let buttons) = AXLogicProElements.labeledButtonsRead(of: sheet, runtime: ax),
              buttons.count == 2,
              let cancel = buttons.first(where: { AXLocalePolicy.cancelButton.labels.contains($0.title) }),
              let ok = buttons.first(where: { AXLocalePolicy.okButton.labels.contains($0.title) }) else { return nil }
        return deleting ? ok.element : cancel.element
    }

    static func regionTempo(params: [String: String], runtime: AXLogicProElements.Runtime,
                            timing: QuantizeTiming = .live, transportStopped: (() -> Bool)? = nil,
                            popupCleaner: PluginPopupMenuCleaner? = nil,
                            escape: (pid_t) -> Void = PopupWatch.escape) async -> ChannelResult {
        let ax = runtime.ax
        let flex = params["flex"].flatMap(Bool.init)
        let entry = params["smart_tempo"]
        let consent = params["delete_flex_markers"]
        var fields: [String: Any] = ["operation": "edit.region_tempo", "write_attempted": false,
                                     "popup": "not_opened"]
        func refuse(_ error: HonestContract.FailureError) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error,
                hint: "Stop transport and select one audio region with the Region inspector visible.", extras: fields))
        }
        if !params.isEmpty {
            guard params["confirmed"] == "true", params.count == (consent == nil ? 2 : 3),
                  flex != nil || entry?.isEmpty == false else { return refuse(.invalidParams) }
            if let consent {
                guard entry != nil, Bool(consent) != nil else { return refuse(.invalidParams) }
            }
        }
        guard let initial = try? quantizeInventory(runtime) else { return refuse(.readbackUnavailable) }
        let scope = initial.scope
        func stopped() -> Bool {
            if let transportStopped { return transportStopped() }
            guard let bar = AXLogicProElements.controlBarResolution(in: scope.window, runtime: runtime).element
            else { return false }
            let boxes = AXLogicProElements.controlBarCheckboxes(in: bar, runtime: runtime)
            return AXLogicProElements.readControlBarCheckboxValue(
                among: boxes, matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false &&
                AXLogicProElements.readControlBarCheckboxValue(
                    among: boxes, matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false
        }
        guard stopped() else { return refuse(.unsupportedState) }
        guard let item = try? regionTempoTarget(scope, ax) else { return refuse(.unsupportedState) }
        func rows(restoring: Bool = false) throws -> TempoRows {
            let fresh = try quantizeInventory(runtime)
            // Disclosures belong to the window. A selection change prevents a
            // setting write but must not strand a section we opened.
            if restoring {
                guard CFEqual(scope.window, fresh.scope.window) else { throw quantizeFailure("window_changed") }
            } else if try !scope.matches(fresh.scope) || !CFEqual(item, regionTempoTarget(fresh.scope, ax)) {
                throw quantizeFailure("target_changed")
            }
            return try TempoRows(fresh, ax)
        }
        var opened: [AXLocalePolicy.LabelSet] = []
        func setSection(_ label: AXLocalePolicy.LabelSet, open: Bool) async throws {
            guard noLogicPopup(runtime) else { throw quantizeFailure("popup") }
            let state = try rows(restoring: !open).disclosure(label)
            if state.open == open { return }
            guard try canPressRegionButton(state.button, ax), !open || OperationTraceContext.canPrepareMenu
            else { throw quantizeFailure("section_disabled") }
            if open { opened.append(label) }
            _ = AXHelpers.performAction(state.button, kAXPressAction as String, runtime: ax)
            let deadline = Date().addingTimeInterval(Double(timing.menuOpenTimeoutMs) / 1000)
            repeat {
                if (try? rows(restoring: !open).disclosure(label).open) == open { return }
                if Task.isCancelled { break }
                await quantizePause(timing)
            } while Date() < deadline
            throw quantizeFailure("section_transition")
        }
        var failure = HonestContract.FailureError.readbackUnavailable
        func drive() async throws -> Bool {
            OperationTraceContext.current?.reserveMenuCleanup?()
            try await setSection(AXLocalePolicy.regionGeneral, open: true)
            try await setSection(AXLocalePolicy.regionMore, open: true)
            let before = try rows().settings(scope)
            let target = before.target
            guard !Task.isCancelled, noLogicPopup(runtime) else { return false }
            guard stopped() else { failure = .unsupportedState; return false }
            if let flex {
                fields["inverse"] = ["flex": before.flex, "confirmed": true]
                if flex != before.flex {
                    let fresh = try rows().settings(scope)
                    guard target.matches(fresh.target), fresh.flex == before.flex,
                          try canPressRegionButton(target.group, ax), noLogicPopup(runtime),
                          OperationTraceContext.canPrepareMenu else { return false }
                    guard stopped() else { failure = .unsupportedState; return false }
                    guard OperationTraceContext.admitMenuChoice() else { failure = OperationTraceContext.menuChoiceError; return false }
                    fields["write_attempted"] = true
                    fields["flex_press_returned"] = AXHelpers.performAction(target.group, kAXPressAction as String, runtime: ax)
                }
            } else if let entry {
                guard PanelWatch.sheets(scope.window, ax)?.isEmpty == true else { return false }
                let result = await chooseInspectorEntry(initial, label: tempoEntry(entry), tempoTitle: entry, tempoTarget: {
                    let fresh = try rows().settings(scope)
                    guard target.matches(fresh.target), target.grid == fresh.target.grid, fresh.flex == before.flex
                    else { throw quantizeFailure("target_changed") }
                    return fresh.target
                }, stopped: stopped, runtime: runtime, timing: timing, popupCleaner: popupCleaner,
                    escape: escape, extras: &fields)
                fields["popup_closed"] = noLogicPopup(runtime)
                if fields["write_attempted"] as? Bool == true || result.isSuccess {
                    fields["inverse"] = ["smart_tempo": target.grid, "confirmed": true] as [String: Any]
                }
                guard result.isSuccess else {
                    if let raw = decodedJSONObject(result.message)?["error"] as? String,
                       let error = HonestContract.FailureError(rawValue: raw) { failure = error }
                    return false
                }
            }
            // While Logic is analysing, a displayed choice alone is not a committed reading.
            let attempted = fields["write_attempted"] as? Bool == true
            var answered = false
            var deadline = Date().addingTimeInterval(Double(timing.readbackTimeoutMs) / 1000)
            let limit = attempted ? OperationTraceContext.current?.deadline?.advanced(by: .seconds(-2)) : nil
            var busy = false
            repeat {
                guard !Task.isCancelled, noLogicPopup(runtime) else { return false }
                busy = false
                if attempted, let entry {
                    guard let sheets = PanelWatch.sheets(scope.window, ax) else { return false }
                    if let sheet = sheets.first {
                        let deleting = consent == "true"
                        guard !answered, sheets.count == 1, tempoEntry(entry) == AXLocalePolicy.regionTempoOff,
                              let button = markerChoice(sheet, deleting: deleting, ax: ax),
                              let current = try? rows().settings(scope), target.matches(current.target),
                              current.target.grid == target.grid, current.flex == before.flex,
                              !deleting || stopped(),
                              let retained = PanelWatch.sheets(scope.window, ax), retained.count == 1,
                              CFEqual(retained[0], sheet),
                              let fresh = markerChoice(sheet, deleting: deleting, ax: ax), CFEqual(fresh, button),
                              !deleting || OperationTraceContext.admitMenuChoice() else {
                            if let info = AXLogicProElements.modalInfo(sheet, runtime: runtime) {
                                fields["dialog_title"] = info.title
                                fields["dialog_buttons"] = info.buttonTitles
                                fields["dialog_button_count"] = info.buttonTitles.count
                            }
                            fields["dialog_texts"] = AXLogicProElements.dialogStaticTexts(of: sheet, runtime: ax)
                            return false
                        }
                        answered = true
                        _ = AXHelpers.performAction(button, kAXPressAction as String, runtime: ax)
                        if deleting {
                            fields["inverse_warning"] = "The inverse restores Smart Tempo but cannot restore deleted manual Flex markers."
                        } else {
                            fields.removeValue(forKey: "inverse")
                        }
                        deadline = Date().addingTimeInterval(Double(timing.readbackTimeoutMs) / 1000)
                        while PanelWatch.sheets(scope.window, ax)?.isEmpty != true {
                            guard !Task.isCancelled, Date() < deadline else { return false }
                            await quantizePause(timing)
                        }
                    }
                }
                if attempted {
                    guard let app = AXLogicProElements.appRoot(runtime: runtime),
                          let windows: [AXUIElement] = AXHelpers.getAttribute(app, "AXWindows", runtime: ax),
                          !windows.isEmpty, !windows.contains(where: { window in
                              let modal: Bool? = AXHelpers.getAttribute(window, "AXModal", runtime: ax)
                              return modal == true || AXLocalePolicy.progressWindowTitleMatches(AXHelpers.getTitle(window, runtime: ax) ?? "")
                          }) else {
                        busy = true
                        failure = .readbackUnavailable
                        await quantizePause(timing)
                        continue
                    }
                }
                if let after = try? rows().settings(scope) {
                    fields["flex"] = after.flex
                    fields["smart_tempo"] = after.target.grid
                    if answered && consent != "true" {
                        guard target.matches(after.target), after.target.grid == target.grid, after.flex == before.flex else {
                            failure = .readbackMismatch
                            return false
                        }
                        fields["write_attempted"] = false
                        fields["changed"] = false
                        fields["reason"] = "flex_markers_would_be_deleted"
                        fields["hint"] = "Pass delete_flex_markers: true to allow Logic to delete manual Flex markers."
                        failure = .unsupportedState
                        return false
                    }
                    if (flex == nil || flex == after.flex) &&
                        (entry == nil || entry == after.target.grid) {
                        fields["changed"] = before.flex != after.flex || target.grid != after.target.grid
                        return true
                    }
                    failure = .readbackMismatch
                }
                await quantizePause(timing)
            } while busy ? (limit.map({ ContinuousClock.now < $0 }) ?? (Date() < deadline)) : Date() < deadline
            return false
        }
        let verified: Bool
        do { verified = try await drive() }
        catch { verified = false; fields["read_stage"] = (error as? QuantizeReadFailure)?.stage }
        var restored = true
        while let label = opened.popLast() {
            if entry != nil, PanelWatch.sheets(scope.window, ax)?.isEmpty != true {
                restored = false
                break
            }
            do {
                try await OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                    try await setSection(label, open: false)
                }
            } catch { restored = false }
        }
        fields["sections_restored"] = restored
        if verified && restored { return .success(HonestContract.encodeStateA(extras: fields)) }
        if fields["write_attempted"] as? Bool == true {
            return .success(HonestContract.encodeStateB(
                reason: failure == .readbackMismatch ? .readbackMismatch : .readbackUnavailable, extras: fields))
        }
        return refuse(failure)
    }
}
