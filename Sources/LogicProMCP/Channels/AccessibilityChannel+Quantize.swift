import ApplicationServices
import Foundation

// The inspector carries the requested grid; Q and the MIDI command do not. A matching inspector
// value certifies a write only while the independently read selection and retained AX target hold.
extension AccessibilityChannel {
    struct QuantizeTiming: Sendable {
        var menuOpenTimeoutMs = 1_500
        var menuCloseTimeoutMs = 1_000
        var readbackTimeoutMs = 1_500
        var pollIntervalMs = 80
        static let live = QuantizeTiming()
        static let immediate = QuantizeTiming(
            menuOpenTimeoutMs: 0, menuCloseTimeoutMs: 0, readbackTimeoutMs: 0, pollIntervalMs: 0)
    }

    struct QuantizeReadFailure: Error {
        let reason: String
        let stage: String
        let status: String
    }

    struct QuantizeScope {
        let window: AXUIElement
        let content: AXUIElement
        let selectionAreas: [AXUIElement]
        let areas: [AXUIElement]
        let headers: [AXUIElement]
        let regions: [AXUIElement]
        let selected: [AXUIElement]

        func matches(_ other: QuantizeScope) -> Bool {
            sameArrangement(other) && AccessibilityChannel.quantizeSameSet(selected, other.selected)
        }

        func sameArrangement(_ other: QuantizeScope) -> Bool {
            CFEqual(window, other.window) && CFEqual(content, other.content)
                && AccessibilityChannel.quantizeSameSet(selectionAreas, other.selectionAreas)
                && AccessibilityChannel.quantizeSameSet(areas, other.areas)
                && AccessibilityChannel.quantizeSameSet(headers, other.headers)
                && AccessibilityChannel.quantizeSameSet(regions, other.regions)
        }
    }

    struct QuantizeTarget {
        let scope: QuantizeScope
        let section: AXUIElement
        let group: AXUIElement
        let value: AXUIElement
        let grid: String

        func matches(_ other: QuantizeTarget) -> Bool {
            scope.matches(other.scope) && CFEqual(section, other.section)
                && CFEqual(group, other.group) && CFEqual(value, other.value)
        }
    }

    typealias QuantizeInventory = (scope: QuantizeScope, nodes: [AXUIElement])

    static func quantizeSelectedRegions(
        params: [String: String], runtime: AXLogicProElements.Runtime = .production,
        timing: QuantizeTiming = .live,
        popupCleaner: PluginPopupMenuCleaner? = nil,
        escape: (pid_t) -> Void = PopupWatch.escape
    ) async -> ChannelResult {
        let grid = params["value"] ?? params["grid"] ?? ""
        var extras: [String: Any] = ["operation": "edit.quantize", "grid": grid, "method": "region_inspector"]
        func refuse(_ error: HonestContract.FailureError, _ reason: String, _ hint: String? = nil) -> ChannelResult {
            extras["quantize_refusal"] = reason
            extras["write_attempted"] = false
            extras["safe_to_retry"] = true
            return .error(HonestContract.encodeStateC(error: error,
                hint: hint ?? "The retained Region inspector target could not be certified (\(reason)).", extras: extras))
        }
        guard let label = AXLocalePolicy.quantizeGridLabels[grid] else {
            return refuse(.invalidParams, "unsupported_grid")
        }
        guard !Task.isCancelled else { return refuse(.readbackUnavailable, "cancelled") }
        let initial: QuantizeInventory
        do {
            initial = try quantizeInventory(runtime)
            extras["regions_selected"] = initial.scope.selected.count
            extras["selection_source"] = "AXSelectedChildren_and_complete_region_census"
            guard !initial.scope.selected.isEmpty else {
                return refuse(.elementNotFound, "selection_empty", "Select a region in Arrange before quantizing.")
            }
            guard try selectedRegionsVisible(initial.scope, runtime.ax) else {
                return refuse(.unsupportedState, "selected_region_out_of_view",
                              "Scroll to bring every selected region into view before quantizing.")
            }
        } catch let failure as QuantizeReadFailure {
            extras["read_stage"] = failure.stage
            extras["read_status"] = failure.status
            return refuse(.readbackUnavailable, failure.reason)
        } catch { return refuse(.readbackUnavailable, "inventory_unavailable") }

        func one(_ inventory: QuantizeInventory, _ fields: inout [String: Any]) async -> ChannelResult {
            await chooseInspectorEntry(inventory, label: label, runtime: runtime, timing: timing,
                              popupCleaner: popupCleaner, escape: escape, extras: &fields)
        }
        let scope = initial.scope
        if scope.selected.count == 1 { return await one(initial, &extras) }

        func reading() -> RegionSelectionReading<AXUIElement>? {
            guard let current = regionSelectionReading(runtime: runtime, requireSelectionFlags: true),
                  current.scopeComplete, quantizeSameSet(current.regions.map(\.item), scope.regions) else { return nil }
            return current
        }
        guard let before = reading() else { return refuse(.readbackUnavailable, "selection_incomplete") }
        let targets = before.regions.filter(\.selected)
        guard quantizeSameSet(targets.map(\.item), scope.selected),
              targets.allSatisfy({ !$0.info.name.isEmpty && $0.info.trackIndex >= 0 && $0.info.startBar > 0 }),
              before.selectedKeysAreUnique else {
            return refuse(.readbackUnavailable, "selection_incomplete")
        }

        func toggle(_ item: AXUIElement) -> Bool {
            AXHelpers.setAttribute(item, kAXSelectedAttribute as String, kCFBooleanTrue, runtime: runtime.ax)
        }
        // Logic shows a changed selection about 0.1 s later (13.0.1, 2026-12-29); a reading before that says the old one.
        func shows(_ items: [AXUIElement], selected: ([AXUIElement]) -> Bool) -> Bool {
            ReadbackPoll.until(bound: 1_000_000, step: 50_000, confirm: false) {
                var on: [AXUIElement] = []
                for item in items {
                    guard let flag = regionSelectionFlag(item, runtime: runtime.ax) else { return false }
                    if flag { on.append(item) }
                }
                return selected(on)
            }
        }
        var borrowed = false
        // Where the last isolation stopped. The answer names it when the selection does not come back.
        var stopped = ""
        func stop(_ stage: String) -> QuantizeInventory? { stopped = stage; return nil }
        // On the way back Logic may still draw the last region anew. Reading again writes nothing.
        func settled(_ restoring: Bool, _ read: () throws -> QuantizeInventory) -> QuantizeInventory? {
            var found: QuantizeInventory?
            _ = ReadbackPoll.until(bound: 1_000_000, step: 50_000, confirm: false) {
                do { found = try read(); return true }
                catch let failure as QuantizeReadFailure {
                    stopped = failure.stage
                    // The individual flags can settle before AXSelectedChildren.
                    return !restoring && failure.stage != "selected_children"
                } catch { stopped = "inventory"; return !restoring }
            }
            return found
        }
        // Only borrow the retained selection. A newly selected outsider is never cleared.
        func isolate(_ wanted: AXUIElement?, expecting: [AXUIElement]? = nil) -> QuantizeInventory? {
            let live = wanted == nil ? settled(true) { try quantizeInventory(runtime) } : try? quantizeInventory(runtime)
            guard let live else { return nil }
            guard scope.sameArrangement(live.scope) else { return stop("arrangement_changed") }
            guard live.scope.selected.allSatisfy({ item in scope.selected.contains { CFEqual(item, $0) } }) else {
                return stop("other_region_selected")
            }
            if let expecting {
                guard quantizeSameSet(live.scope.selected, expecting),
                      (try? selectedRegionsVisible(live.scope, runtime.ax)) == true else { return nil }
            }
            for item in live.scope.selected where wanted.map({ !CFEqual(item, $0) }) ?? true {
                guard wanted == nil || (!Task.isCancelled && OperationTraceContext.canPrepareMenu),
                      regionSelectionFlag(item, runtime: runtime.ax) == true else { return stop("region_flag") }
                borrowed = true
                _ = toggle(item)
            }
            if let wanted, regionSelectionFlag(wanted, runtime: runtime.ax) == false {
                guard !Task.isCancelled, OperationTraceContext.canPrepareMenu else { return nil }
                borrowed = true
                _ = toggle(wanted)
            }
            let desired = wanted.map { [$0] } ?? []
            guard shows(scope.regions, selected: { quantizeSameSet($0, desired) }) else { return stop("flags_unsettled") }
            // Retry only a failed reading, never a toggle or a changed arrangement.
            guard let fresh = settled(wanted == nil, { try quantizeInventory(runtime, clearingForRestore: wanted == nil) }) else { return nil }
            guard scope.sameArrangement(fresh.scope) else { return stop("arrangement_changed") }
            guard quantizeSameSet(fresh.scope.selected, desired) else { return stop("selection_changed") }
            return fresh
        }

        var rows: [[String: Any]] = targets.map {
            ["name": $0.info.name, "track": $0.info.trackIndex, "start_bar": $0.info.startBar, "not_attempted": true]
        }
        var failed = false
        var wrote = false
        var expected = scope.selected
        OperationTraceContext.current?.reserveMenuCleanup?()
        for (i, target) in targets.enumerated() {
            rows[i]["not_attempted"] = nil
            guard !Task.isCancelled, OperationTraceContext.canPrepareMenu else {
                rows[i]["error"] = Task.isCancelled ? "cancelled" : OperationTraceContext.menuChoiceError.rawValue
                failed = true
                break
            }
            guard let inventory = isolate(target.item, expecting: expected),
                  (try? selectedRegionsVisible(inventory.scope, runtime.ax)) == true else {
                rows[i]["error"] = "selection_unconfirmed"
                failed = true
                break
            }
            expected = [target.item]
            var fields: [String: Any] = [:]
            let result = await one(inventory, &fields)
            if let number = fields["quantize_popup_window"] { extras["quantize_popup_window"] = number }
            wrote = wrote || fields["item_press_returned"] != nil
            for key in ["before", "after", "changed"] { rows[i][key] = fields[key] }
            guard result.isSuccess else {
                rows[i]["error"] = fields["quantize_refusal"] ?? "readback_unavailable"
                failed = true
                break
            }
        }
        let restored: RegionSelectionRestoreOutcome
        if !borrowed { restored = .unchanged }
        else if isolate(nil) == nil { restored = .notRestored }
        else {
            stopped = "restore"
            restored = restoreRegionSelection(before: before, read: {
                var now: RegionSelectionReading<AXUIElement>?
                _ = ReadbackPoll.until(bound: 1_000_000, step: 50_000, confirm: false) { now = reading(); return now != nil }
                return now
            }, select: { item in
                guard regionSelectionFlag(item, runtime: runtime.ax) == false else { return false }
                return toggle(item) && shows([item], selected: { !$0.isEmpty })
            }, settle: { if timing.pollIntervalMs > 0 { usleep(350_000) } })
        }
        let back = !borrowed || ((restored == .restored || restored == .unchanged)
            && (try? scope.matches(quantizeInventory(runtime).scope)) == true)
        extras["regions"] = rows
        extras["region_selection"] = back ? restored.rawValue : "not_restored"
        if !back { extras["region_selection_stopped_at"] = stopped }
        extras["write_attempted"] = wrote
        if back && !failed { return .success(HonestContract.encodeStateA(extras: extras)) }
        extras["safe_to_retry"] = false
        if wrote || !back { return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras)) }
        return .error(HonestContract.encodeStateC(error: .readbackUnavailable,
            hint: "Check the failed region before quantizing again.", extras: extras))
    }

    static func selectedRegionsVisible(_ scope: QuantizeScope, _ ax: AXHelpers.Runtime) throws -> Bool {
        let window = try quantizeFrame(scope.window, ax)
        return try scope.selected.allSatisfy { window.intersects(try quantizeFrame($0, ax)) }
    }

    static func chooseInspectorEntry(
        _ initial: QuantizeInventory, label: AXLocalePolicy.LabelSet?,
        tempoTitle: String? = nil, tempoTarget: (() throws -> QuantizeTarget)? = nil,
        stopped: () -> Bool = { true },
        runtime: AXLogicProElements.Runtime, timing: QuantizeTiming,
        popupCleaner: PluginPopupMenuCleaner?, escape: (pid_t) -> Void, extras: inout [String: Any]
    ) async -> ChannelResult {
        func currentTarget() throws -> QuantizeTarget {
            if let tempoTarget { return try tempoTarget() }
            return try quantizeTarget(runtime)
        }
        var written = false
        var cleanupNeeded = false
        var ownedPopup: QuantizeTarget?
        var watch: PopupWatch?
        var popupNumber: Int?
        var ownedMenu: AXUIElement?
        var opened: [(window: AXUIElement, level: InspectorLevel)] = []
        func restoreSection() async -> Bool {
            var restored = true
            while let held = opened.popLast() {
                let closed = await restoreQuantizeSection(held.window, held.level, runtime, timing)
                extras[held.level == .region ? "region_inspector_restored" : "quantize_section_restored"] = closed
                restored = restored && closed
            }
            return restored
        }
        func refusal(_ error: HonestContract.FailureError, _ reason: String) async -> ChannelResult {
            // Finish dismissal before touching the two disclosure buttons.
            if let watch, let popupNumber, watch.held(runtime, popupNumber: popupNumber) {
                escape(watch.pid)
                let deadline = Date().addingTimeInterval(Double(timing.menuCloseTimeoutMs) / 1000)
                repeat {
                    if noLogicPopup(runtime) || Task.isCancelled { break }
                    await quantizePause(timing)
                } while Date() < deadline
                extras["popup"] = noLogicPopup(runtime) ? "dismissed" : "still_open"
            }
            let restored = await restoreSection()
            var hint = "The retained Region inspector target could not be certified (\(reason))."
            if reason == "region_inspector_unavailable" {
                hint = "Show the Inspector and expand its Region section. The Region and Quantize controls could not be identified."
            } else if reason == "region_inspector_did_not_open" {
                hint = "The Region section did not expose its Quantize heading."
            }
            if reason == "quantize_section_did_not_open" {
                hint = "The Quantize section did not expose its grid button."
            }
            if !restored || reason == "region_inspector_restoration_unconfirmed" {
                hint = "Check the Region inspector. The original section states could not be confirmed."
            }
            extras[tempoTarget == nil ? "quantize_refusal" : "region_tempo_refusal"] = reason
            extras["write_attempted"] = written
            extras["safe_to_retry"] = !written && restored && reason != "region_inspector_restoration_unconfirmed"
            return .error(HonestContract.encodeStateC(
                error: error, hint: hint, extras: extras))
        }
        func success() async -> ChannelResult {
            guard await restoreSection() else {
                return await refusal(.readbackUnavailable, "region_inspector_restoration_unconfirmed")
            }
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        func cleanup() -> Bool {
            OperationTraceContext.$dismissingOwnedMenu.withValue(true) { closeOwnedPopup() }
        }
        func closeOwnedPopup() -> Bool {
            cleanupNeeded = false
            // A global Logic-menu cleaner could cancel a menu the user opened after our baseline.
            // Retain the unique newly observed menu; never guess a target or post global Escape.
            guard let popup = ownedPopup, let menu = ownedMenu else {
                extras["popup"] = "ownership_unavailable"; return false
            }
            do {
                let menus = try quantizeMenus(popup, runtime)
                guard menus.isEmpty || (menus.count == 1 && CFEqual(menus[0], menu)) else {
                    extras["popup"] = "ownership_changed"; return false
                }
                var clean = true
                if !menus.isEmpty && quantizePopupNumber(runtime) != popupNumber {
                    extras["popup"] = "ownership_changed"; return false
                }
                if let popupCleaner {
                    // Explicit fake seam: even its clean result cannot replace the independent
                    // own-menu absence and global CG observations below.
                    let outcome = popupCleaner(runtime)
                    extras["popup"] = quantizeCloseState(outcome)
                    clean = outcome.isClean
                } else if !menus.isEmpty {
                    guard case .success(let actions) = AXHelpers.getActionNamesResult(menu, runtime: runtime.ax),
                          actions.contains(kAXCancelAction as String) else {
                        extras["popup"] = "still_open"; return false
                    }
                    let stillAttached = try quantizeMenus(popup, runtime)
                    guard stillAttached.count == 1, CFEqual(stillAttached[0], menu), quantizePopupNumber(runtime) == popupNumber else {
                        extras["popup"] = "ownership_changed"; return false
                    }
                    extras["popup_cancel_returned"] = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime.ax)
                    extras["popup"] = "dismissed"
                } else { extras["popup"] = "closed" }
                guard try quantizeMenus(popup, runtime).isEmpty else {
                    extras["popup"] = "still_open"; return false
                }
                guard let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else {
                    extras["popup"] = "unread"; return false
                }
                guard LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 else {
                    extras["popup"] = "still_open"; return false
                }
                return clean
            } catch { extras["popup"] = "unread"; return false }
        }
        guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
        do {
            // AXPress can return after the deadline with the popup already visible.
            // Reserve dismissal before borrowing UI, never extend choice admission.
            OperationTraceContext.current?.reserveMenuCleanup?()
            let target: QuantizeTarget
            if let tempoTarget {
                target = try tempoTarget()
            } else {
                var section = try regionSection(initial.nodes, runtime.ax)
                for level in [InspectorLevel.region, .quantize] {
                    guard let control = section.closedButton(level) else { continue }
                    guard noLogicPopup(runtime), try canPressRegionButton(control, runtime.ax), OperationTraceContext.canPrepareMenu else {
                        return await refusal(.readbackUnavailable, "region_inspector_unavailable")
                    }
                    opened.append((initial.scope.window, level))
                    extras[level == .region ? "region_inspector_press_returned" : "quantize_section_press_returned"] =
                        AXHelpers.performAction(control, kAXPressAction as String, runtime: runtime.ax)
                    let deadline = Date().addingTimeInterval(Double(timing.menuOpenTimeoutMs) / 1000)
                    var observed: RegionSection?
                    repeat {
                        guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
                        let fresh = try quantizeInventory(runtime)
                        guard initial.scope.matches(fresh.scope), try selectedRegionsVisible(fresh.scope, runtime.ax) else {
                            return await refusal(.readbackUnavailable, "target_changed")
                        }
                        if let current = try? regionSection(fresh.nodes, runtime.ax), current.isOpen(level) {
                            observed = current
                            break
                        }
                        await quantizePause(timing)
                    } while Date() < deadline
                    guard let observed else {
                        return await refusal(.readbackUnavailable, level == .region
                            ? "region_inspector_did_not_open" : "quantize_section_did_not_open")
                    }
                    section = observed
                }
                target = try quantizeTarget(section, initial.scope, runtime.ax)
            }
            let before = target.grid
            extras["before"] = before
            guard try quantizeMenus(target, runtime).isEmpty,
                  let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList(),
                  LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 else {
                return await refusal(.readbackUnavailable, "preexisting_or_unread_popup")
            }
            guard try target.matches(currentTarget()) else {
                return await refusal(.readbackUnavailable, "target_changed")
            }
            if tempoTarget == nil, label?.matches(before, mode: .exact) == true {
                guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
                guard try gridValue(target.value, runtime.ax) == before,
                      try target.matches(currentTarget()) else {
                    return await refusal(.readbackUnavailable, "target_changed")
                }
                guard quantizePopupAbsenceCertified(target, runtime) else {
                    return await refusal(.readbackUnavailable, "popup_cleanup_unconfirmed")
                }
                guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
                extras["after"] = before; extras["changed"] = false
                extras["verify_source"] = "region_inspector_quantize_value"
                extras["write_attempted"] = false
                return await success()
            }
            guard try quantizeBool(target.value, kAXEnabledAttribute as String, runtime.ax, stage: "popup_enabled") else {
                return await refusal(.elementNotFound, "popup_disabled")
            }
            guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
            watch = PopupWatch(runtime)
            guard watch != nil, quantizePopupAbsenceCertified(target, runtime) else {
                return await refusal(.readbackUnavailable, "preexisting_or_unread_popup")
            }
            guard OperationTraceContext.canPrepareMenu else {
                let error = OperationTraceContext.menuChoiceError
                return await refusal(error, error.rawValue)
            }
            written = tempoTarget == nil; cleanupNeeded = true
            ownedPopup = target
            // Logic can answer AXPress with cannotComplete even when the menu opens. Observe the
            // new menu, not the action's return code, and retain that exact menu for the leaf.
            extras["popup_press_returned"] = AXHelpers.performAction(target.value, kAXPressAction as String, runtime: runtime.ax)
            var menus: [AXUIElement] = []
            /// False when another popup stands where the first one was seen.
            func observeOpenedMenu() throws -> Bool {
                guard let number = quantizePopupNumber(runtime) else { return true }
                if popupNumber == nil {
                    popupNumber = number
                    extras["quantize_popup_window"] = number
                }
                guard number == popupNumber else { return false }
                menus = try OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                    try quantizeMenus(target, runtime)
                }
                return true
            }
            let openDeadline = Date().addingTimeInterval(Double(timing.menuOpenTimeoutMs) / 1000)
            var same = true
            repeat {
                same = try observeOpenedMenu()
                if !same || !menus.isEmpty || Task.isCancelled { break }
                await quantizePause(timing)
            } while Date() < openDeadline
            // The menu can appear during the last pause. Without this look nobody owned it, and it
            // stayed open in front of Logic (13.0.1, 2026-12-28: a pause that outlasted the deadline).
            if same, menus.isEmpty { _ = try observeOpenedMenu() }
            extras["menus_opened"] = menus.count
            guard OperationTraceContext.canPrepareMenu else {
                if menus.count == 1 { ownedMenu = menus[0] }
                _ = cleanup()
                written = false
                let error = OperationTraceContext.menuChoiceError
                return await refusal(error, error.rawValue)
            }
            guard menus.count == 1, let menu = menus.first else {
                _ = cleanup(); return await refusal(.elementNotFound, "menu_unavailable")
            }
            ownedMenu = menu
            if tempoTarget != nil {
                let entries = try quantizeChildren(menu, runtime.ax).compactMap { child -> String? in
                    guard try quantizeString(child, "AXRole", runtime.ax, stage: "role") == "AXMenuItem",
                          let title = try quantizeString(child, "AXTitle", runtime.ax, stage: "title"),
                          !title.isEmpty else { return nil }
                    return title
                }
                extras["entries"] = entries
                guard label != nil, tempoEntry(before) != nil, entries.contains(before) else {
                    _ = cleanup()
                    return await refusal(.invalidParams, "unknown_tempo_entry")
                }
            }
            guard let label else {
                _ = cleanup()
                return await refusal(.invalidParams, "missing_label")
            }
            let items = try quantizeMenuItems(menu, label: label, before: before, ax: runtime.ax, tempoTitle: tempoTitle)
            extras["matching_items"] = items.count
            guard items.count == 1, let item = items.first else {
                _ = cleanup(); return await refusal(.elementNotFound, tempoTitle == nil ? "grid_item_unavailable" : "tempo_item_unavailable")
            }
            // Re-read rather than rebind: a same-count replacement is still a different target.
            do {
                guard try target.matches(currentTarget()) else {
                    _ = cleanup(); return await refusal(.readbackUnavailable, "target_changed")
                }
            } catch let failure as QuantizeReadFailure {
                extras["read_stage"] = failure.stage
                extras["read_status"] = failure.status
                _ = cleanup(); return await refusal(.readbackUnavailable, "target_changed")
            } catch {
                _ = cleanup(); return await refusal(.readbackUnavailable, "target_changed")
            }
            let retainedMenus = try quantizeMenus(target, runtime)
            let retainedItems = try quantizeMenuItems(menu, label: label, before: before, ax: runtime.ax, tempoTitle: tempoTitle)
            guard quantizePopupNumber(runtime) == popupNumber, retainedMenus.count == 1, CFEqual(retainedMenus[0], menu),
                  retainedItems.count == 1, CFEqual(retainedItems[0], item),
                  try quantizeBool(item, kAXEnabledAttribute as String, runtime.ax, stage: "item_enabled") else {
                _ = cleanup(); return await refusal(.elementNotFound, tempoTitle == nil ? "grid_item_changed_or_disabled" : "tempo_item_changed_or_disabled")
            }
            guard stopped() else {
                _ = cleanup()
                return await refusal(.unsupportedState, "transport_running")
            }
            if tempoTitle == before {
                guard cleanup() else { return await refusal(.readbackUnavailable, "popup_cleanup_unconfirmed") }
                return await success()
            }
            guard OperationTraceContext.admitMenuChoice() else {
                _ = cleanup()
                written = false
                let error = OperationTraceContext.menuChoiceError
                return await refusal(error, error.rawValue)
            }
            written = true
            extras["item_press_returned"] = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime.ax)
            let closeDeadline = Date().addingTimeInterval(Double(timing.menuCloseTimeoutMs) / 1000)
            repeat {
                if Task.isCancelled { break }
                if try quantizeMenus(target, runtime).isEmpty,
                   let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList(),
                   LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0 { break }
                await quantizePause(timing)
            } while Date() < closeDeadline
            let clean = cleanup()
            guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
            guard clean, try quantizeMenus(target, runtime).isEmpty else {
                return await refusal(.readbackUnavailable, "popup_cleanup_unconfirmed")
            }
            if tempoTarget != nil {
                extras["write_attempted"] = written
                return await success()
            }
            let readbackDeadline = Date().addingTimeInterval(Double(timing.readbackTimeoutMs) / 1000)
            repeat {
                guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
                do {
                    guard try target.matches(currentTarget()) else {
                        return await refusal(.readbackUnavailable, "target_changed")
                    }
                } catch { return await refusal(.readbackUnavailable, "target_changed") }
                let after = try gridValue(target.value, runtime.ax)
                extras["after"] = after ?? NSNull()
                if label.matches(after, mode: .exact) {
                    do {
                        guard try target.matches(currentTarget()) else {
                            return await refusal(.readbackUnavailable, "target_changed")
                        }
                    } catch { return await refusal(.readbackUnavailable, "target_changed") }
                    guard quantizePopupAbsenceCertified(target, runtime) else {
                        return await refusal(.readbackUnavailable, "popup_cleanup_unconfirmed")
                    }
                    guard !Task.isCancelled else { return await refusal(.readbackUnavailable, "cancelled") }
                    extras["changed"] = true; extras["write_attempted"] = true
                    extras["verify_source"] = "region_inspector_quantize_value"
                    return await success()
                }
                await quantizePause(timing)
            } while Date() < readbackDeadline
            return await refusal(.readbackMismatch, "grid_readback_mismatch")
        } catch let failure as QuantizeReadFailure {
            if cleanupNeeded { _ = cleanup() }
            extras["read_stage"] = failure.stage; extras["read_status"] = failure.status
            return await refusal(.readbackUnavailable, failure.reason)
        } catch {
            if cleanupNeeded { _ = cleanup() }
            return await refusal(.readbackUnavailable, "inventory_unavailable")
        }
    }

    static func quantizeInventory(_ runtime: AXLogicProElements.Runtime, clearingForRestore: Bool = false) throws -> QuantizeInventory {
        let ax = runtime.ax
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { throw quantizeFailure("app") }
        let windows = try quantizeElements(app, kAXWindowsAttribute as String, ax, stage: "windows")
        guard let raw = try quantizeRaw(app, kAXMainWindowAttribute as String, ax, stage: "main_window"),
              CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw quantizeFailure("main_window") }
        let window = unsafeDowncast(raw, to: AXUIElement.self)
        guard windows.contains(where: { CFEqual($0, window) }),
              try quantizeString(window, kAXRoleAttribute as String, ax, stage: "window_role") == kAXWindowRole as String else {
            throw quantizeFailure("main_window")
        }
        let subrole = try quantizeString(window, kAXSubroleAttribute as String, ax, stage: "window_subrole")
        guard subrole != kAXDialogSubrole as String, subrole != kAXSystemDialogSubrole as String else {
            throw quantizeFailure("main_window")
        }
        let nodes = try quantizeWalk(window, ax)
        let contents = try nodes.filter {
            try quantizeString($0, kAXRoleAttribute as String, ax, stage: "content_role") == kAXGroupRole as String
                && AXLocalePolicy.trackContentExplicit.containsNormalized(
                try quantizeString($0, kAXDescriptionAttribute as String, ax, stage: "content_description") ?? "")
        }
        guard contents.count == 1, let content = contents.first else { throw quantizeFailure("track_content") }
        let contentNodes = try quantizeWalk(content, ax)
        let areas = try contentNodes.filter {
            try quantizeString($0, kAXRoleAttribute as String, ax, stage: "area_role") == "AXLayoutArea"
        }
        // Logic can publish disjoint track-background areas, or nest them under an
        // arrangement area. Read every outermost area's aggregate; never pick one track.
        let areaCensuses = try areas.map { (area: $0, nodes: try quantizeWalk($0, ax)) }
        let owners = areaCensuses.filter { census in
            !areaCensuses.contains { other in
                !CFEqual(other.area, census.area)
                    && other.nodes.contains { CFEqual($0, census.area) }
            }
        }
        guard !owners.isEmpty else {
            throw quantizeFailure("selection_area", status: "candidate_count_\(areas.count)")
        }
        var regions: [AXUIElement] = [], selected: [AXUIElement] = []
        for node in contentNodes {
            if try quantizeString(node, kAXRoleAttribute as String, ax, stage: "region_role") == kAXLayoutItemRole as String {
                guard owners.filter({ owner in owner.nodes.contains { CFEqual($0, node) } }).count == 1 else {
                    throw quantizeFailure("region_owner")
                }
                let help = try quantizeString(node, kAXHelpAttribute as String, ax, stage: "region_help")
                guard isRegionHelp(help ?? "") else { throw quantizeFailure("region_help") }
                regions.append(node)
                if try quantizeBool(node, kAXSelectedAttribute as String, ax, stage: "region_selected") { selected.append(node) }
            }
        }
        // The viewport census alone cannot prove that offscreen selected regions are absent. Require
        // AX's independently readable aggregate and exact CF membership, never a count-only fallback.
        for owner in owners {
            let aggregate: [AXUIElement]
            do {
                aggregate = try quantizeElements(owner.area, kAXSelectedChildrenAttribute as String, ax, stage: "selected_children")
            } catch let failure as QuantizeReadFailure where clearingForRestore && selected.isEmpty
                && (failure.status == "malformed_or_absent" || Int(failure.status) != nil) {
                // Only between clearing and restoring the retained set. All flags are off,
                // and both edit authorization and final verification still require the aggregate.
                continue
            }
            let selectedInArea = selected.filter { region in owner.nodes.contains { CFEqual($0, region) } }
            guard quantizeSameSet(aggregate, selectedInArea) else { throw quantizeFailure("selected_children") }
        }
        let headers: [AXUIElement]
        switch AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) {
        case .read(let read) where !read.isEmpty: headers = read
        case .unreadable(let stage, let status): throw QuantizeReadFailure(reason: "inventory_unavailable", stage: stage, status: status)
        default: throw quantizeFailure("track_headers")
        }
        return (QuantizeScope(window: window, content: content, selectionAreas: owners.map(\.area), areas: areas,
                              headers: headers, regions: regions, selected: selected), nodes)
    }

    private static func quantizeTarget(_ runtime: AXLogicProElements.Runtime) throws -> QuantizeTarget {
        let inventory = try quantizeInventory(runtime)
        guard try selectedRegionsVisible(inventory.scope, runtime.ax) else { throw quantizeFailure("selected_region_out_of_view") }
        return try quantizeTarget(regionSection(inventory.nodes, runtime.ax), inventory.scope, runtime.ax)
    }

    private enum InspectorLevel { case region, quantize }

    // Logic 13 keeps the same chevron identifier in both states. The Region
    // header and the expanded controls are siblings in the inner AXGroup.
    private enum RegionSection {
        case folded(AXUIElement)
        case quantizeFolded(AXUIElement, AXUIElement)
        case expanded(AXUIElement, AXUIElement, AXUIElement, AXUIElement)

        func closedButton(_ level: InspectorLevel) -> AXUIElement? {
            switch (level, self) {
            case (.region, .folded(let button)), (.quantize, .quantizeFolded(_, let button)): return button
            default: return nil
            }
        }

        func openButton(_ level: InspectorLevel) -> AXUIElement? {
            switch (level, self) {
            case (.region, .quantizeFolded(let button, _)), (.region, .expanded(let button, _, _, _)),
                 (.quantize, .expanded(_, let button, _, _)): return button
            default: return nil
            }
        }

        func isOpen(_ level: InspectorLevel) -> Bool { openButton(level) != nil }
    }

    private static func gridValue(_ button: AXUIElement, _ ax: AXHelpers.Runtime) throws -> String? {
        guard let description = try quantizeString(button, "AXDescription", ax, stage: "grid_description"),
              let separator = description.range(of: ", "),
              AXLocalePolicy.quantizeModePopupValue.matches(String(description[..<separator.lowerBound])) else { return nil }
        let value = description[separator.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private static func regionSection(_ nodes: [AXUIElement], _ ax: AXHelpers.Runtime) throws -> RegionSection {
        let (outer, region, controls) = try regionControls(nodes, ax)
        if controls.isEmpty { return .folded(region) }
        let headings = try controls.indices.filter {
            try quantizeString(controls[$0], "AXRole", ax, stage: "inspector_role") == "AXButton"
                && AXLocalePolicy.quantizeModePopupValue.matches(quantizeString(controls[$0], "AXDescription", ax, stage: "inspector_description"))
        }
        guard headings.count == 1, let index = headings.first else { throw quantizeFailure("quantize_heading") }
        let heading = controls[index]
        guard let group = controls.dropFirst(index + 1).first,
              try quantizeString(group, "AXRole", ax, stage: "inspector_role") == "AXGroup" else {
            return .quantizeFolded(region, heading)
        }
        return .expanded(region, heading, outer, group)
    }

    static func regionControls(_ nodes: [AXUIElement], _ ax: AXHelpers.Runtime) throws
        -> (AXUIElement, AXUIElement, [AXUIElement]) {
        func role(_ node: AXUIElement) throws -> String? {
            try quantizeString(node, "AXRole", ax, stage: "inspector_role")
        }
        func children(_ node: AXUIElement, _ wanted: String) throws -> [AXUIElement] {
            try quantizeChildren(node, ax).filter { try role($0) == wanted }
        }
        func description(_ node: AXUIElement) throws -> String? {
            try quantizeString(node, "AXDescription", ax, stage: "inspector_description")
        }
        let inspectors = try nodes.filter {
            try role($0) == "AXGroup" && AXLocalePolicy.mixerInspectorContext.matches(description($0))
        }
        guard inspectors.count == 1 else { throw quantizeFailure("inspector", status: "count_\(inspectors.count)") }
        let lists = try children(inspectors[0], "AXList")
        guard lists.count == 1 else { throw quantizeFailure("inspector_list", status: "count_\(lists.count)") }
        var matches: [(AXUIElement, AXUIElement, [AXUIElement])] = []
        for group in try children(lists[0], "AXGroup") {
            for header in try children(group, "AXGroup") {
                // The scrolling Inspector wraps each section in its full-width
                // title. Keep Track controls out of the Region disclosure's scope.
                let direct = try quantizeChildren(header, ax)
                for scroll in direct where try role(scroll) == "AXScrollArea" {
                    let rows = try quantizeChildren(scroll, ax)
                    for (index, title) in rows.enumerated() where try role(title) == "AXButton" {
                        guard let text = try description(title), let split = text.range(of: ", "),
                              AXLocalePolicy.regionHelpKeyword.matches(String(text[..<split.lowerBound])),
                              !text[split.upperBound...].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                        #if DEBUG
                        LanguageTrace.compared("region header: button with title")
                        #endif
                        let nested = try quantizeChildren(title, ax)
                        for disclosure in nested where try role(disclosure) == "AXButton" {
                            guard let label = try description(disclosure),
                                  label == String(text[..<split.lowerBound]) else { continue }
                            // Logic 13 draws the controls beside the expanded
                            // title. Never search into the Track section.
                            let following = rows.dropFirst(index + 1)
                            let ends = try following.indices.filter { i in
                                guard try role(rows[i]) == "AXButton", let name = try description(rows[i]),
                                      let separator = name.range(of: ", ") else { return false }
                                let heading = String(name[..<separator.lowerBound])
                                return try children(rows[i], "AXButton").contains(where: { child in
                                    try description(child) == heading
                                })
                            }
                            guard following.isEmpty || ends.count == 1 else { throw quantizeFailure("region_boundary") }
                            let controls = following.prefix(upTo: ends.first ?? following.endIndex)
                            matches.append((group, disclosure, nested + Array(controls)))
                        }
                    }
                }
                let contents = direct
                for button in contents where try role(button) == "AXButton" {
                    guard let label = try description(button), AXLocalePolicy.regionHelpKeyword.matches(label) else { continue }
                    #if DEBUG
                    LanguageTrace.compared("region header: button with title")
                    #endif
                    // The full-width title can be a second button ("Region, <name>").
                    // Only the separate, exactly labelled disclosure may be pressed.
                    let titles = try contents.filter { element in
                        guard try role(element) == "AXButton", let title = try description(element),
                              title.hasPrefix(label + ", ") else { return false }
                        return !title.dropFirst(label.count + 2).trimmingCharacters(in: .whitespaces).isEmpty
                    }
                    guard titles.count <= 1 else { throw quantizeFailure("region_title") }
                    let staticHeading = try contents.contains(where: { text in
                        guard try role(text) == "AXStaticText",
                              let value = try quantizeString(text, "AXValue", ax, stage: "region_heading") else { return false }
                        return value.trimmingCharacters(in: .whitespacesAndNewlines)
                            .range(of: label, options: [.anchored, .caseInsensitive]) != nil
                    })
                    guard staticHeading || !titles.isEmpty else { continue }
                    matches.append((group, button, contents.filter { element in
                        !titles.contains(where: { CFEqual(element, $0) })
                    }))
                }
            }
        }
        guard matches.count == 1, let (outer, region, contents) = matches.first else {
            throw QuantizeReadFailure(reason: "region_inspector_unavailable", stage: "region_header",
                                      status: "count_\(matches.count)")
        }
        let controls = try contents.filter { try !CFEqual($0, region) && role($0) != "AXStaticText" }
        return (outer, region, controls)
    }

    // A malformed grid must still allow restoration of both disclosures.
    private static func quantizeTarget(_ section: RegionSection, _ scope: QuantizeScope,
                                       _ ax: AXHelpers.Runtime) throws -> QuantizeTarget {
        guard case let .expanded(_, _, outer, group) = section else { throw quantizeFailure("grid_button") }
        let buttons = try quantizeChildren(group, ax).filter {
            try quantizeString($0, "AXRole", ax, stage: "grid_role") == "AXButton"
        }
        let grids = try buttons.compactMap { button -> (AXUIElement, String)? in
            guard let grid = try gridValue(button, ax) else { return nil }
            return (button, grid)
        }
        guard buttons.count == 2, grids.count == 1, let (button, grid) = grids.first else {
            throw quantizeFailure("grid_button", status: "count_\(grids.count)")
        }
        return QuantizeTarget(scope: scope, section: outer, group: group, value: button, grid: grid)
    }

    static func canPressRegionButton(_ button: AXUIElement, _ ax: AXHelpers.Runtime) throws -> Bool {
        // The measured header omits AXEnabled. Respect an explicit disabled state.
        guard let raw = try quantizeRaw(button, "AXEnabled", ax, stage: "region_enabled") else { return true }
        return CFGetTypeID(raw) == CFBooleanGetTypeID() && (raw as? Bool) == true
    }

    static func noLogicPopup(_ runtime: AXLogicProElements.Runtime) -> Bool {
        guard let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else { return false }
        return LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0
    }

    private static func restoreQuantizeSection(_ window: AXUIElement, _ level: InspectorLevel,
                                               _ runtime: AXLogicProElements.Runtime, _ timing: QuantizeTiming) async -> Bool {
        func current() -> RegionSection? {
            guard let app = AXLogicProElements.appRoot(runtime: runtime),
                  let main: AXUIElement = AXHelpers.getAttribute(app, "AXMainWindow", runtime: runtime.ax),
                  CFEqual(main, window), noLogicPopup(runtime) else { return nil }
            return try? regionSection(quantizeWalk(window, runtime.ax), runtime.ax)
        }
        guard let section = current() else { return false }
        if section.closedButton(level) != nil { return true }
        guard let button = section.openButton(level), (try? canPressRegionButton(button, runtime.ax)) == true else { return false }
        _ = AXHelpers.performAction(button, kAXPressAction as String, runtime: runtime.ax)
        let deadline = Date().addingTimeInterval(Double(timing.menuCloseTimeoutMs) / 1000)
        repeat {
            if current()?.closedButton(level) != nil { return true }
            if Task.isCancelled { break }
            await quantizePause(timing)
        } while Date() < deadline
        return false
    }

    static func quantizeFailure(_ stage: String, status: String = "unavailable") -> QuantizeReadFailure {
        QuantizeReadFailure(reason: stage == "selected_children" ? "selection_children_unavailable" : "inventory_unavailable",
                            stage: stage, status: status)
    }

    static func quantizeRaw(_ element: AXUIElement, _ attribute: String, _ ax: AXHelpers.Runtime,
                                    stage: String) throws -> AnyObject? {
        let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(element, attribute, runtime: ax)
        switch read {
        case .success(let value): return value
        case .failure(let error):
            if error.isDefinitiveAbsence { return nil }
            throw quantizeFailure(stage, status: error.diagnosticLabel)
        }
    }

    static func quantizeString(_ element: AXUIElement, _ attribute: String, _ ax: AXHelpers.Runtime,
                                       stage: String) throws -> String? {
        guard let raw = try quantizeRaw(element, attribute, ax, stage: stage) else { return nil }
        guard CFGetTypeID(raw) == CFStringGetTypeID(), let value = raw as? String else {
            throw quantizeFailure(stage, status: "malformed")
        }
        return value
    }

    private static func quantizeBool(_ element: AXUIElement, _ attribute: String, _ ax: AXHelpers.Runtime,
                                     stage: String) throws -> Bool {
        guard let raw = try quantizeRaw(element, attribute, ax, stage: stage),
              CFGetTypeID(raw) == CFBooleanGetTypeID(), let value = raw as? Bool else {
            throw quantizeFailure(stage, status: "malformed_or_absent")
        }
        return value
    }

    private static func quantizeElements(_ element: AXUIElement, _ attribute: String, _ ax: AXHelpers.Runtime,
                                         stage: String) throws -> [AXUIElement] {
        guard let raw = try quantizeRaw(element, attribute, ax, stage: stage),
              CFGetTypeID(raw) == CFArrayGetTypeID() else { throw quantizeFailure(stage, status: "malformed_or_absent") }
        let array = unsafeDowncast(raw, to: CFArray.self)
        var elements: [AXUIElement] = []
        for index in 0..<CFArrayGetCount(array) {
            guard let pointer = CFArrayGetValueAtIndex(array, index) else { throw quantizeFailure(stage, status: "malformed") }
            let member = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
            guard CFGetTypeID(member) == AXUIElementGetTypeID() else { throw quantizeFailure(stage, status: "malformed") }
            let element = unsafeDowncast(member, to: AXUIElement.self)
            guard !elements.contains(where: { CFEqual($0, element) }) else { throw quantizeFailure(stage, status: "duplicate") }
            elements.append(element)
        }
        return elements
    }

    private static func quantizeChildren(_ element: AXUIElement, _ ax: AXHelpers.Runtime) throws -> [AXUIElement] {
        switch AXHelpers.childrenResult(element, runtime: ax) {
        case .success(let children): return children
        case .failure(let error):
            if error.isDefinitiveAbsence { return [] }
            throw quantizeFailure("children", status: error.diagnosticLabel)
        }
    }

    static func quantizeWalk(_ root: AXUIElement, _ ax: AXHelpers.Runtime) throws -> [AXUIElement] {
        var nodes: [AXUIElement] = []
        func walk(_ node: AXUIElement, _ depth: Int) throws {
            guard depth <= 32 else { throw quantizeFailure("census_bound") }
            guard let role = try quantizeString(node, kAXRoleAttribute as String, ax, stage: "role") else { throw quantizeFailure("role") }
            // Menus can alias their AX children. They are not arrangement authority;
            // the retained popup's unique menu and grid leaf are verified separately.
            if role == kAXMenuRole as String { return }
            guard !nodes.contains(where: { CFEqual($0, node) }) else { throw quantizeFailure("census_bound") }
            nodes.append(node)
            // Neither the arrangement nor the Inspector lies in a table. With the Event List open its
            // cells answer AXChildren with -25200, and quantize refused for them (13.0.1, 2026-12-28).
            if AXHelpers.contentTableRoles.contains(role) { return }
            // Text-field editor children are not arrangement/inspector authority; their lazy AX
            // children are not used to infer a complete region set or discover the grid button.
            if role == kAXTextFieldRole as String { return }
            for child in try quantizeChildren(node, ax) { try walk(child, depth + 1) }
        }
        try walk(root, 0)
        return nodes
    }

    private static func quantizeFrame(_ element: AXUIElement, _ ax: AXHelpers.Runtime) throws -> CGRect {
        guard let position = try quantizeRaw(element, kAXPositionAttribute as String, ax, stage: "position"),
              let size = try quantizeRaw(element, kAXSizeAttribute as String, ax, stage: "size"),
              CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { throw quantizeFailure("frame") }
        let p = unsafeDowncast(position, to: AXValue.self), s = unsafeDowncast(size, to: AXValue.self)
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetType(p) == .cgPoint, AXValueGetType(s) == .cgSize,
              AXValueGetValue(p, .cgPoint, &point), AXValueGetValue(s, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { throw quantizeFailure("frame", status: "malformed") }
        return CGRect(origin: point, size: dimensions)
    }

    private static func quantizeSameSet(_ a: [AXUIElement], _ b: [AXUIElement]) -> Bool {
        a.count == b.count && a.allSatisfy { element in b.contains { CFEqual(element, $0) } }
    }

    private static func quantizePopupNumber(_ runtime: AXLogicProElements.Runtime) -> Int? {
        guard let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else { return nil }
        let menus = LogicOnScreenWindows.logicOwned(windows, logicPID: pid).filter {
            $0.layer == LogicOnScreenWindows.popupMenuLevel
        }
        return menus.count == 1 ? menus[0].number : nil
    }

    // The Logic 13 grid button has no menu child. Follow the probe's scoped roots,
    // coalescing aliases when the focused item also leads to the same menu.
    private static func quantizeMenus(_ target: QuantizeTarget, _ runtime: AXLogicProElements.Runtime) throws -> [AXUIElement] {
        let ax = runtime.ax
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else { throw quantizeFailure("app") }
        var menus: [AXUIElement] = []
        func collect(_ node: AXUIElement) throws -> Bool {
            guard let role = try quantizeString(node, "AXRole", ax, stage: "menu_role") else {
                throw quantizeFailure("menu_role")
            }
            guard role == "AXMenu" else { return false }
            if !menus.contains(where: { CFEqual($0, node) }) { menus.append(node) }
            return true
        }
        for root in [app, target.scope.window] {
            for child in try quantizeChildren(root, ax) { _ = try collect(child) }
        }
        func descend(_ root: AXUIElement, depth: Int) throws {
            guard depth > 0 else { return }
            for child in try quantizeChildren(root, ax) {
                if try !collect(child) { try descend(child, depth: depth - 1) }
            }
        }
        try descend(target.section, depth: 8)
        var focus: AXUIElement? = AXHelpers.getAttribute(app, "AXFocusedUIElement", runtime: ax)
        for _ in 0..<5 {
            guard let node = focus else { break }
            if try collect(node) { break }
            focus = AXHelpers.getAttribute(node, "AXParent", runtime: ax)
        }
        return menus
    }

    static func isGridItem(_ title: String, identifier: String) -> Bool {
        AXLocalePolicy.plain(identifier) == AXLocalePolicy.plain(title)
    }

    static func isTranslatedCommand(_ title: String, identifier: String) -> Bool {
        !identifier.contains(where: \.isNumber) && !title.contains(where: \.isNumber) && !isGridItem(title, identifier: identifier)
    }

    private static func quantizeMenuItems(_ menu: AXUIElement, label: AXLocalePolicy.LabelSet,
                                          before: String, ax: AXHelpers.Runtime, tempoTitle: String?) throws -> [AXUIElement] {
        var matches: [AXUIElement] = []
        var marked: [String] = []
        var seen: [AXUIElement] = []
        for item in try quantizeChildren(menu, ax) {
            if seen.contains(where: { CFEqual($0, item) }) { continue }
            seen.append(item)
            let role = try quantizeString(item, "AXRole", ax, stage: "item_role")
            let name = try quantizeString(item, "AXTitle", ax, stage: "item_title")
            let id = try quantizeString(item, "AXIdentifier", ax, stage: "item_identifier")
            // Logic 13.0.1 draws separators between the groups: no title, no identifier, not enabled.
            if role == "AXMenuItem", name == "", (id ?? "").isEmpty,
               try !quantizeBool(item, kAXEnabledAttribute as String, ax, stage: "item_separator") { continue }
            // French Logic draws Swing titles with a normal space but uses NBSP in the identifier.
            // The commands after the grids ("Make Groove Template") are translated and keep their English
            // identifier (13.0.1 ko, ja). They are no grid: no number, not marked, and not the one that is wanted.
            #if DEBUG
            if tempoTitle == nil, let title = name, let id {
                LanguageTrace.parses("quantizeItem", id + "\n" + title)
                LanguageTrace.compared("grid menu: identifier with title")
            }
            #endif
            if tempoTitle == nil, role == "AXMenuItem", let title = name, !title.isEmpty, let identifier = id, !identifier.isEmpty,
               isTranslatedCommand(title, identifier: identifier), !label.matches(title, mode: .exact),
               try quantizeString(item, "AXMenuItemMarkChar", ax, stage: "item_mark") ?? "" == "" { continue }
            guard role == "AXMenuItem", let title = name,
                  tempoTitle != nil || id.map({ isGridItem(title, identifier: $0) }) == true else {
                throw quantizeFailure("grid_item_identity", status:
                    "index=\(seen.count - 1) role=\(role ?? "nil") title=\(String(reflecting: name))"
                    + " identifier=\(String(reflecting: id))")
            }
            if let mark = try quantizeString(item, "AXMenuItemMarkChar", ax, stage: "item_mark"), !mark.isEmpty {
                marked.append(title)
            }
            if let tempoTitle {
                if title == tempoTitle && label.labels.contains(title) { matches.append(item) }
            } else if label.matches(title, mode: .exact) { matches.append(item) }
        }
        guard marked == [before] || (tempoTitle != nil && marked.isEmpty) else { throw quantizeFailure("grid_current_item") }
        return matches
    }

    static func quantizePause(_ timing: QuantizeTiming) async {
        if timing.pollIntervalMs > 0 { try? await Task.sleep(for: .milliseconds(timing.pollIntervalMs)) }
    }

    // A later popup cannot inherit the earlier cleanup certificate. This is a final fresh
    // observation, not an atomic lock on Logic or permission to dismiss a different menu.
    private static func quantizePopupAbsenceCertified(_ popup: QuantizeTarget, _ runtime: AXLogicProElements.Runtime) -> Bool {
        do {
            guard try quantizeMenus(popup, runtime).isEmpty,
                  let pid = runtime.logicProPID(), let windows = runtime.onScreenWindowList() else { return false }
            return LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0
        } catch { return false }
    }

    private static func quantizeCloseState(_ outcome: PluginPopupMenuCleanupOutcome) -> String {
        switch outcome {
        case .noPopupObserved: return "closed"
        case .dismissed: return "dismissed"
        case .popupCountUnavailable: return "unread"
        case .couldNotDismiss: return "still_open"
        }
    }
}
