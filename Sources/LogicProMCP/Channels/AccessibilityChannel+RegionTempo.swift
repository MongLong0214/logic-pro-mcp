import ApplicationServices
import Foundation

extension AccessibilityChannel {
    static func tempoEntry(_ title: String) -> AXLocalePolicy.LabelSet? {
        AXLocalePolicy.regionTempoEntries.first { $0.labels.contains(title) }
    }

    // The selection is the address. Never borrow a selection or infer audio from a name.
    static func regionTempoTarget(_ scope: QuantizeScope, _ ax: AXHelpers.Runtime) throws -> AXUIElement {
        guard scope.selected.count == 1, let item = scope.selected.first,
              let help = try quantizeString(item, "AXHelp", ax, stage: "region_help"),
              classifyRegionKind(name: "", help: help) == "audio",
              try selectedRegionsVisible(scope, ax) else { throw quantizeFailure("one_selected_audio_region") }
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

    static func regionTempo(params: [String: String], runtime: AXLogicProElements.Runtime,
                            timing: QuantizeTiming = .live, transportStopped: (() -> Bool)? = nil,
                            popupCleaner: PluginPopupMenuCleaner? = nil,
                            escape: (pid_t) -> Void = PopupWatch.escape) async -> ChannelResult {
        let ax = runtime.ax
        let flex = params["flex"].flatMap(Bool.init)
        let entry = params["smart_tempo"]
        var fields: [String: Any] = ["operation": "edit.region_tempo", "write_attempted": false,
                                     "popup": "not_opened"]
        func refuse(_ error: HonestContract.FailureError) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error,
                hint: "Stop transport and select one audio region with the Region inspector visible.", extras: fields))
        }
        guard params.isEmpty || (params.count == 2 && params["confirmed"] == "true" &&
            (flex != nil || entry?.isEmpty == false)) else { return refuse(.invalidParams) }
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
            let deadline = Date().addingTimeInterval(Double(timing.readbackTimeoutMs) / 1000)
            let limit = attempted ? OperationTraceContext.current?.deadline?.advanced(by: .seconds(-2)) : nil
            var busy = false
            repeat {
                guard !Task.isCancelled, noLogicPopup(runtime) else { return false }
                busy = false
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
