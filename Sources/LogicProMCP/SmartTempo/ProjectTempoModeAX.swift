import AppKit
@preconcurrency import ApplicationServices

extension ProjectTempoMode {
    static func bound(pageDocument: String?, to document: String, matchingDocuments: [String?]) -> Bool {
        if let pageDocument { return pageDocument.utf8.elementsEqual(document.utf8) }
        return !matchingDocuments.isEmpty && matchingDocuments.allSatisfy {
            $0?.utf8.elementsEqual(document.utf8) == true
        }
    }

    var parameter: String { self == .autoMatch ? "automatic" : rawValue }

    static func displayed(_ value: String?) -> Self? {
        if AXLocalePolicy.keepProjectTempo.matches(value) { return .keep }
        if AXLocalePolicy.adaptProjectTempo.matches(value) { return .adapt }
        if AXLocalePolicy.automaticProjectTempo.matches(value) { return .autoMatch }
        return nil
    }

    /// A change is verified only by another visit. The first page's popup
    /// can reflect the menu choice before the setting has been committed.
    static func visit(
        requested: Self?, alreadyOpen: Bool, stopped: () -> Bool,
        open: () -> Bool, read: () -> Self?, choose: (Self, Self) -> Bool, close: () -> Bool
    ) -> ChannelResult {
        var extras: [String: Any] = ["operation": "project.tempo_mode", "write_attempted": false,
                                     "settings_already_open": alreadyOpen]
        var opened = false
        var ownsPage = false
        var closed = false
        var attempted = false
        var initial: Self?
        var observed: Self?
        var failure = HonestContract.FailureError.readbackUnavailable
        func drive() {
            guard stopped() else { failure = .unsupportedState; return }
            if !alreadyOpen {
                opened = open()
                ownsPage = opened
                guard opened else { return }
            }
            guard let before = read() else {
                if alreadyOpen { failure = .unsupportedState }
                return
            }
            initial = before
            guard let requested else { observed = before; return }
            extras["requested"] = requested.parameter
            guard stopped() else { failure = .unsupportedState; return }
            if requested != before {
                attempted = choose(before, requested)
                guard attempted else { return }
            }
            extras["inverse"] = ["mode": before.parameter, "confirmed": true] as [String: Any]
            guard OperationTraceContext.canPrepareMenu else { return }
            closed = close()
            guard closed else { return }
            ownsPage = false
            let reopened = OperationTraceContext.$dismissingOwnedMenu.withValue(alreadyOpen) { open() }
            guard reopened else { return }
            opened = true
            ownsPage = !alreadyOpen
            observed = read()
        }
        OperationTraceContext.current?.reserveMenuCleanup?()
        drive()
        if ownsPage {
            closed = OperationTraceContext.$dismissingOwnedMenu.withValue(true) { close() }
        }
        extras["settings_opened"] = opened
        extras["settings_closed"] = closed
        extras["write_attempted"] = attempted
        extras["initial"] = initial?.parameter
        extras["observed"] = observed?.parameter
        extras["mode"] = observed?.parameter
        if let observed, (requested == nil || requested == observed), alreadyOpen || closed {
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        if attempted {
            return .success(HonestContract.encodeStateB(
                reason: observed == nil || observed == requested ? .readbackUnavailable : .readbackMismatch,
                extras: extras))
        }
        return .error(HonestContract.encodeStateC(error: failure,
            hint: "Use a stopped project with Smart Tempo accessible. An existing settings page is left in place.",
            extras: extras))
    }
}

extension AccessibilityChannel {
    static func isSettingsWindow(_ title: String, of project: String) -> Bool {
        AXLocalePolicy.projectSettingsWindowTitle.labels.contains { title == project + " - " + $0 }
    }

    static func projectTempoMode(params: [String: String], runtime: AXLogicProElements.Runtime,
                                 activate: () -> Bool) -> ChannelResult {
        let requested = ProjectTempoMode.allCases.first { $0.parameter == params["mode"] }
        func refuse(_ error: HonestContract.FailureError) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, extras: [
                "operation": "project.tempo_mode", "write_attempted": false]))
        }
        guard params.isEmpty || (params.count == 2 && requested != nil && params["confirmed"] == "true")
        else { return refuse(.invalidParams) }
        let ax = runtime.ax
        guard let pid = runtime.logicProPID(), let app = AXLogicProElements.appRoot(runtime: runtime),
              case .found(let arrange) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
              let title = AXHelpers.getTitle(arrange, runtime: ax),
              let project = arrangeWindowTitleComponents(title)?.projectName,
              case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(arrange, runtime: runtime),
              !document.isEmpty else { return refuse(.readbackUnavailable) }
        func windows() -> [AXUIElement]? { AXHelpers.getAttribute(app, "AXWindows", runtime: ax) }
        func matches(_ window: AXUIElement) -> Bool {
            guard let name = AXHelpers.getTitle(window, runtime: ax) else { return false }
            return isSettingsWindow(name, of: project)
        }
        func bound(_ page: AXUIElement, in list: [AXUIElement]) -> Bool {
            guard case .success(let path) = AXLogicProElements.projectPickerDocumentRead(page, runtime: runtime)
            else { return false }
            var documents: [String?] = []
            if path == nil {
                for window in list {
                    let title: Result<String?, AXHelpers.AXStatusError> =
                        AXHelpers.getAttributeResult(window, kAXTitleAttribute, runtime: ax)
                    if case .failure(let error) = title, !error.isDefinitiveAbsence { return false }
                    guard let name = try? title.get(), arrangeWindowTitleComponents(name)?.projectName == project
                    else { continue }
                    documents.append(try? AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime).get())
                }
            }
            return ProjectTempoMode.bound(pageDocument: path, to: document, matchingDocuments: documents)
        }
        func held() -> Bool {
            guard !Task.isCancelled, runtime.logicProPID() == pid, ProcessUtils.focusedApplicationPID() == pid,
                  case .found(let current) = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime),
                  CFEqual(current, arrange), AXHelpers.getTitle(current, runtime: ax) == title,
                  case .success(.some(let path)) = AXLogicProElements.projectPickerDocumentRead(current, runtime: runtime)
            else { return false }
            return path.utf8.elementsEqual(document.utf8)
        }
        guard let bar = AXLogicProElements.controlBarResolution(in: arrange, runtime: runtime).element else {
            return refuse(.unsupportedState)
        }
        func stopped() -> Bool {
            let boxes = AXLogicProElements.controlBarCheckboxes(in: bar, runtime: runtime)
            return AXLogicProElements.readControlBarCheckboxValue(
                among: boxes, matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false &&
                AXLogicProElements.readControlBarCheckboxValue(
                    among: boxes, matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false
        }
        guard stopped() else { return refuse(.unsupportedState) }
        let front = ProcessUtils.keyboardOwnershipObservation()
        guard let previous = front.focusedApplicationPID ?? front.keyboardOwnerPID,
              let prior = NSRunningApplication(processIdentifier: previous),
              OperationTraceContext.canPrepareMenu else { return refuse(.unsupportedState) }
        defer {
            if previous != pid, !prior.isTerminated, ProcessUtils.focusedApplicationPID() == pid {
                _ = prior.activate()
                for _ in 0..<20 {
                    if ProcessUtils.focusedApplicationPID() != pid { break }
                    usleep(50_000)
                }
            }
        }
        guard FrontmostGate.prepare(isFrontmost: { ProcessUtils.focusedApplicationPID() == pid },
                                    activate: activate, sleepMicros: { usleep($0) }).isReady,
              held(), let baseline = windows() else { return refuse(.unsupportedState) }
        let existing = baseline.filter(matches)
        guard existing.count <= 1, existing.allSatisfy({ bound($0, in: baseline) }) else { return refuse(.unsupportedState) }
        var page = existing.first
        func wait(_ check: () -> Bool) -> Bool {
            for _ in 0..<40 {
                if check() { return true }
                usleep(50_000)
            }
            return check()
        }
        let initiallyOpen = page != nil
        func open() -> Bool {
            guard held(), let old = windows(), !old.contains(where: matches),
                  case .found(let item) = AXLogicProElements.menuItemRead(labelPath: [
                    AXLocalePolicy.fileMenuBar, AXLocalePolicy.projectSettingsMenuItem,
                    AXLocalePolicy.smartTempoSettingsMenuItem], runtime: runtime), held() else { return false }
            guard initiallyOpen || OperationTraceContext.canPrepareMenu else { return false }
            _ = AXHelpers.performAction(item, "AXPress", runtime: ax)
            return OperationTraceContext.$dismissingOwnedMenu.withValue(true) {
                wait {
                    guard let found = windows()?.filter(matches), found.count == 1, let new = found.first,
                          !old.contains(where: { CFEqual($0, new) }) else { return false }
                    page = new
                    return true
                }
            }
        }
        func close() -> Bool {
            guard let window = page, matches(window), let list = windows(),
                  list.contains(where: { CFEqual($0, window) }), bound(window, in: list),
                  ProcessUtils.focusedApplicationPID() == pid,
                  let button: AXUIElement = AXHelpers.getAttribute(window, "AXCloseButton", runtime: ax)
            else { return false }
            _ = AXHelpers.performAction(button, "AXPress", runtime: ax)
            return wait { windows()?.contains(where: { CFEqual($0, window) }) == false }
        }
        func popup() -> (AXUIElement, ProjectTempoMode)? {
            // 13.0.1: both are direct children. The popup has neither a title
            // nor a description. Its separate static label identifies the page.
            guard let page, matches(page), let list = windows(), bound(page, in: list),
                  list.contains(where: { CFEqual($0, page) }),
                  case .success(let children) = AXHelpers.childrenResult(page, runtime: ax),
                  children.contains(where: {
                      AXHelpers.getRole($0, runtime: ax) == "AXStaticText" &&
                      AXLocalePolicy.projectTempoModeLabel.matches(AXHelpers.getValue($0, runtime: ax) as? String)
                  }) else { return nil }
            let choices = children.filter {
                // Its identifier is a number of the page's file, so the value tells it: one of the three modes.
                AXHelpers.getRole($0, runtime: ax) == "AXPopUpButton" &&
                ProjectTempoMode.displayed(AXHelpers.getValue($0, runtime: ax) as? String) != nil
            }
            guard choices.count == 1, let button = choices.first,
                  let mode = ProjectTempoMode.displayed(AXHelpers.getValue(button, runtime: ax) as? String)
            else { return nil }
            return (button, mode)
        }
        return ProjectTempoMode.visit(requested: requested, alreadyOpen: page != nil, stopped: stopped,
            open: open, read: {
                guard wait({ popup() != nil }), held() else { return nil }
                return popup()?.1
            }, choose: { initial, wanted in
                guard let (button, current) = popup(), current == initial, held() else { return false }
                return ControlBarDisplayMode.chooseTempoMode(in: button, from: initial, to: wanted, runtime: ax) {
                    guard held(), stopped(), let (live, value) = popup() else { return false }
                    return CFEqual(button, live) && value == initial
                }
            }, close: close)
    }
}
