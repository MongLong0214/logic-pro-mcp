@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation

/// Drives consented MIDI Key Command inspection and metronome Learn in one owned window.
///
/// The session owns only a Key Commands window it opened itself. It refuses a
/// pre-existing window rather than overwriting the operator's filter state, types
/// only after positive focus proof, delegates exact row/column association to the
/// status-preserving AX surface reader, and publishes an inspection only after the
/// owned window is observed closed.
enum MIDIKeyCommandCheckSession {
    typealias Outcome = MIDIKeyCommandSetup.CheckResult

    struct Runtime: Sendable {
        var activateLogic: @Sendable () -> Void
        var logicIsFrontmost: @Sendable () -> Bool
        var postOptionK: @Sendable () -> Bool
        var typeText: @Sendable (String, () -> Bool) -> Bool
        var sleep: @Sendable (Double) -> Void
        var isCancelled: @Sendable () -> Bool
        var ownsGate: @Sendable () -> Bool
        var uiLocale: @Sendable () -> String?
        var ax: AXHelpers.Runtime
        var elements: AXLogicProElements.Runtime

        static func production(ownsGate: @escaping @Sendable () -> Bool,
                               isCancelled: @escaping @Sendable () -> Bool = { Task.isCancelled }) -> Runtime {
            Runtime(
                activateLogic: { _ = ProcessUtils.Runtime.production.activateLogicPro() },
                logicIsFrontmost: ProcessUtils.Runtime.production.logicIsFrontmost,
                postOptionK: {
                    AXMouseHelper.Runtime.production.postFlaggedKeyEvent(40, .maskAlternate)
                },
                typeText: { text, permitsKey in
                    AXMouseHelper.typeText(text, isCancelled: { !permitsKey() || Task.isCancelled || !ownsGate() })
                },
                sleep: { Thread.sleep(forTimeInterval: $0) },
                isCancelled: isCancelled,
                ownsGate: ownsGate,
                uiLocale: { AXLogicProElements.logicUILocaleIdentifier() },
                ax: .production,
                elements: .production
            )
        }
    }

    private struct WindowCensus {
        let allWindows: [AXUIElement]
        let candidates: [AXUIElement]
    }

    private enum WindowCensusResult {
        case observed(WindowCensus)
        case undetermined(String)
    }

    private enum OpenedWindowResult {
        case found(AXUIElement)
        case failed(stage: String)
    }

    static func commandNames(operation: String, query: String, locale: String?) -> Set<String> {
        guard operation == "edit.bounce_in_place", let locale,
              let row = AXLocaleValues.midiCommandBounceInPlaceRow[locale] else { return [query] }
        return [query, row]
    }

    static func inspect(
        entries: [MIDIKeyCommandBindingCatalog.Entry],
        runtime: Runtime
    ) -> Outcome {
        guard runtime.ownsGate(), !runtime.isCancelled() else {
            return .failed(stage: "ownership_lost", cleanupConfirmed: true)
        }
        let locale = runtime.uiLocale()
        let queries = entries.compactMap { MIDIKeyCommandBindingCatalog.searchQuery(for: $0, locale: locale) }
        guard !entries.isEmpty, queries.count == entries.count, Set(queries).count == entries.count else {
            return .failed(stage: "command_name_unknown_for_locale", cleanupConfirmed: true)
        }

        let window: AXUIElement
        switch open(runtime: runtime) {
        case .ready(let owned): window = owned
        case .failed(let stage, let cleanup): return .failed(stage: stage, cleanupConfirmed: cleanup)
        }
        func cleanup() -> Bool {
            guard runtime.ownsGate() else { return false }
            return close(window: window, runtime: runtime)
        }
        var readings: [MIDIKeyCommandSetup.Inspection] = []
        for (entry, query) in zip(entries, queries) {
            if case .failed(let stage, let cleanup) = filter(
                window: window, query: query, locale: locale, runtime: runtime
            ) {
                return .failed(stage: stage, cleanupConfirmed: cleanup)
            }
            let labels = MIDIKeyCommandSurfaceResolver.Labels(
                commandNames: commandNames(operation: entry.operation, query: query, locale: locale),
                controlSurfaceColumnTitles: Set(AXLocalePolicy.keyCommandsControlSurfaceColumnTitle.labels)
            )
            readings.append(map(MIDIKeyCommandAXSurface.read(
                in: window, entry: entry, labels: labels, runtime: runtime.ax
            )))
        }
        guard cleanup() else {
            return .failed(stage: "close_key_commands", cleanupConfirmed: false)
        }
        return .inspected(readings)
    }

    private enum Prepared {
        case ready(AXUIElement)
        case failed(stage: String, cleanupConfirmed: Bool)
    }

    private static func open(runtime: Runtime) -> Prepared {
        guard runtime.ownsGate(), !runtime.isCancelled() else {
            return .failed(stage: "ownership_lost", cleanupConfirmed: true)
        }
        let initialCensus: WindowCensus
        switch keyCommandsWindowCensus(runtime: runtime) {
        case .observed(let census):
            initialCensus = census
        case .undetermined:
            return .failed(stage: "key_commands_window_unreadable", cleanupConfirmed: true)
        }
        guard initialCensus.candidates.isEmpty else {
            return .failed(stage: "key_commands_in_use", cleanupConfirmed: true)
        }

        runtime.activateLogic()
        runtime.sleep(0.4)
        guard runtime.ownsGate(), !runtime.isCancelled() else {
            return .failed(stage: "ownership_lost", cleanupConfirmed: true)
        }
        // Activation and its settling delay create a user-interaction race. Re-read
        // immediately before Option-K and retain every existing window identity;
        // only one subsequently observed Key Commands window whose identity is new
        // can become session-owned.
        let baseline: WindowCensus
        switch keyCommandsWindowCensus(runtime: runtime) {
        case .observed(let census):
            baseline = census
        case .undetermined:
            return .failed(stage: "key_commands_window_unreadable", cleanupConfirmed: true)
        }
        guard baseline.candidates.isEmpty else {
            return .failed(stage: "key_commands_in_use", cleanupConfirmed: true)
        }
        guard runtime.logicIsFrontmost(), runtime.ownsGate(), !runtime.isCancelled(),
              runtime.postOptionK() else {
            return .failed(stage: "open_key_commands", cleanupConfirmed: true)
        }
        let window: AXUIElement
        switch openedWindow(after: baseline, runtime: runtime) {
        case .found(let observed):
            window = observed
        case .failed(let stage):
            return .failed(stage: stage, cleanupConfirmed: false)
        }

        return .ready(window)
    }

    private static func filter(
        window: AXUIElement, query: String, locale: String?, runtime: Runtime
    ) -> Prepared {
        func cleanup() -> Bool {
            guard runtime.ownsGate() else { return false }
            return close(window: window, runtime: runtime)
        }
        func fail(_ stage: String) -> Prepared {
            .failed(stage: stage, cleanupConfirmed: cleanup())
        }

        guard runtime.ownsGate(), !runtime.isCancelled() else { return fail("ownership_lost") }
        guard case .observed(let current) = keyCommandsWindowCensus(runtime: runtime),
              current.candidates.count == 1, CFEqual(current.candidates[0], window),
              let search = searchField(in: window, runtime: runtime) else { return fail("search_field") }
        func held() -> Bool {
            guard runtime.logicIsFrontmost(), runtime.uiLocale() == locale,
                  case .observed(let census) = keyCommandsWindowCensus(runtime: runtime),
                  census.candidates.count == 1, CFEqual(census.candidates[0], window),
                  let front = census.allWindows.first, CFEqual(front, window),
                  let live = searchField(in: window, runtime: runtime), CFEqual(live, search)
            else { return false }
            return runtime.ownsGate() && !runtime.isCancelled()
        }
        guard held() else { return fail("search_focus") }
        _ = AXHelpers.setAttribute(search, kAXValueAttribute, "" as CFTypeRef, runtime: runtime.ax)
        guard held() else { return fail("search_focus") }
        _ = AXHelpers.setAttribute(search, kAXFocusedAttribute, kCFBooleanTrue, runtime: runtime.ax)
        runtime.sleep(0.3)
        guard held(), focused(search, runtime: runtime) == true,
              let cleared: String = AXHelpers.getAttribute(search, kAXValueAttribute, runtime: runtime.ax),
              cleared.isEmpty else { return fail("search_focus") }
        guard runtime.ownsGate(), !runtime.isCancelled() else { return fail("ownership_lost") }
        guard runtime.typeText(query, {
            held() && focused(search, runtime: runtime) == true && runtime.logicIsFrontmost()
                && runtime.ownsGate() && !runtime.isCancelled()
        }) else { return fail("search_type") }
        runtime.sleep(0.4)
        guard runtime.ownsGate(), !runtime.isCancelled() else { return fail("ownership_lost") }
        guard held(), let typed: String = AXHelpers.getAttribute(search, kAXValueAttribute, runtime: runtime.ax),
              typed == query else { return fail("search_readback") }

        return .ready(search)
    }

    static func learn(
        entry: MIDIKeyCommandBindingCatalog.Entry,
        runtime: Runtime,
        send: @escaping MIDIKeyCommandLearnSession.Sender
    ) async -> MIDIKeyCommandSetup.LearnResult {
        guard MIDIKeyCommandBindingCatalog.learnable.contains(entry), let locale = runtime.uiLocale(),
              let query = MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: locale) else {
            return .failed(stage: "command_name_unknown_for_locale", cleanupConfirmed: true, writeAttempted: false)
        }
        let window: AXUIElement
        switch open(runtime: runtime) {
        case .ready(let owned): window = owned
        case .failed(let stage, let cleanup):
            return .failed(stage: stage, cleanupConfirmed: cleanup, writeAttempted: false)
        }
        switch filter(window: window, query: query, locale: locale, runtime: runtime) {
        case .failed(let stage, let cleanup):
            return .failed(stage: stage, cleanupConfirmed: cleanup, writeAttempted: false)
        case .ready(let search):
            @Sendable func ownedWindow() -> AXUIElement? {
                guard runtime.ownsGate(), runtime.logicIsFrontmost(),
                      runtime.uiLocale() == locale,
                      case .observed(let census) = keyCommandsWindowCensus(runtime: runtime),
                      census.candidates.count == 1, let current = census.candidates.first,
                      CFEqual(current, window),
                      let front = census.allWindows.first, CFEqual(front, window),
                      let field = searchField(in: window, runtime: runtime), CFEqual(field, search),
                      AXHelpers.getValue(field, runtime: runtime.ax) as? String == query
                else { return nil }
                switch AXHelpers.getAXUIElementArrayRead(window, "AXSheets", runtime: runtime.ax) {
                case .success(.elements(let sheets)) where sheets.isEmpty: break
                case .success(.absent): break
                case .failure(let error) where error.isDefinitiveAbsence: break
                default: return nil
                }
                return window
            }
            let outcome = await MIDIKeyCommandLearnSession.run(entry: entry, runtime: .init(
                ax: runtime.ax,
                ownedWindow: ownedWindow,
                locale: runtime.uiLocale,
                permitsMutation: runtime.ownsGate,
                isCancelled: runtime.isCancelled,
                send: send,
                settle: { try? await Task.sleep(for: .milliseconds(100)) }
            ))
            // A dialog, changed target or lost gate forbids even a cleanup click.
            // Only a final observation of the retained, selected target
            // with Learn disarmed authorizes closing the window.
            switch outcome {
            case .failed(let stage, let disarmed, let attempted):
                let cleaned = attempted && disarmed && ownedWindow() != nil && close(window: window, runtime: runtime)
                return .failed(stage: stage, cleanupConfirmed: cleaned, writeAttempted: attempted)
            case .conflict(_, let attempted):
                return .conflict(cleanupConfirmed: false, writeAttempted: attempted)
            case .learnedAndObserved:
                guard ownedWindow() != nil, close(window: window, runtime: runtime) else {
                    return .failed(stage: "close_key_commands", cleanupConfirmed: false, writeAttempted: true)
                }
                guard runtime.ownsGate(), !runtime.isCancelled() else {
                    return .failed(stage: "ownership_lost", cleanupConfirmed: true, writeAttempted: true)
                }
            }
            return outcome
        }
    }

    private static func map(_ outcome: MIDIKeyCommandAXSurface.Outcome) -> MIDIKeyCommandSetup.Inspection {
        switch outcome {
        case .resolved(_, _, let observation):
            switch observation {
            case .missing: return .missing
            case .provisional: return .provisional
            case .matchingLabelUnverifiedSource: return .matchingLabelUnverifiedSource
            case .conflicting: return .conflicting
            case .unreadable: return .unreadable
            case .otherSurfaceAssignment: return .otherSurfaceAssignment
            }
        case .refused(let resolution):
            switch resolution {
            case .commandUnavailable: return .unknownCommand
            case .ambiguousCommand, .ambiguousAssignment: return .ambiguous
            case .columnUnavailable, .assignmentUnavailable, .geometryUnreadable:
                return .unreadable
            case .resolved:
                return .unreadable
            }
        case .unreadableSurface, .scanIncomplete:
            return .unreadable
        }
    }

    private static func keyCommandsWindowCensus(runtime: Runtime) -> WindowCensusResult {
        guard let app = AXLogicProElements.appRoot(runtime: runtime.elements) else {
            return .undetermined("app")
        }
        let read: Result<[AXUIElement]?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            app,
            kAXWindowsAttribute,
            runtime: runtime.ax
        )
        guard case .success(let maybeWindows) = read else { return .undetermined("windows") }
        let windows = maybeWindows ?? []
        var candidates: [AXUIElement] = []
        for window in windows {
            let titleRead: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                window,
                kAXTitleAttribute,
                runtime: runtime.ax
            )
            let title: String?
            switch titleRead {
            case .success(nil):
                title = nil
            case .success(let value):
                guard let text = value as? String else { return .undetermined("title_type") }
                title = text
            case .failure(let error) where error.isDefinitiveAbsence:
                title = nil
            case .failure:
                return .undetermined("title")
            }
            guard AXLocalePolicy.keyCommandsWindowTitle.matches(title, mode: .contains) else {
                continue
            }
            let document: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                window,
                kAXDocumentAttribute,
                runtime: runtime.ax
            )
            switch document {
            case .success(nil):
                candidates.append(window)
            case .failure(let error) where error.isDefinitiveAbsence:
                candidates.append(window)
            case .success:
                continue
            case .failure:
                return .undetermined("document")
            }
        }
        return .observed(.init(
            allWindows: windows,
            candidates: candidates
        ))
    }

    private static func openedWindow(
        after baseline: WindowCensus,
        runtime: Runtime,
        deadline: Double = 4.0
    ) -> OpenedWindowResult {
        let step = 0.2
        var elapsed = 0.0
        // Option-K can expose a partially constructed window. Poll the full
        // census again without reposting, typing into or closing an unknown window.
        var failureStage = "open_key_commands"
        while elapsed <= deadline {
            guard runtime.ownsGate(), !runtime.isCancelled() else { return .failed(stage: "ownership_lost") }
            switch keyCommandsWindowCensus(runtime: runtime) {
            case .undetermined(let attribute):
                failureStage = "key_commands_window_unreadable_\(attribute)"
            case .observed(let census):
                failureStage = "open_key_commands"
                if census.candidates.count > 1 {
                    return .failed(stage: "key_commands_window_ambiguous")
                }
                if let candidate = census.candidates.first {
                    guard !baseline.allWindows.contains(where: { CFEqual($0, candidate) }) else {
                        return .failed(stage: "key_commands_window_identity_mismatch")
                    }
                    return .found(candidate)
                }
            }
            if runtime.isCancelled() || !runtime.ownsGate() {
                return .failed(stage: "ownership_lost")
            }
            runtime.sleep(step)
            elapsed += step
        }
        return .failed(stage: failureStage)
    }

    private static func searchField(in root: AXUIElement, runtime: Runtime) -> AXUIElement? {
        var queue = [root]
        var cursor = 0
        var visited = Set<Int>()
        while cursor < queue.count, visited.count < 6_000 {
            let element = queue[cursor]
            cursor += 1
            let id = Int(bitPattern: Unmanaged.passUnretained(element).toOpaque())
            guard visited.insert(id).inserted else { continue }
            let role = AXHelpers.getRole(element, runtime: runtime.ax)
            let subrole: String? = AXHelpers.getAttribute(
                element,
                kAXSubroleAttribute,
                runtime: runtime.ax
            )
            if role == "AXSearchField" || subrole == (kAXSearchFieldSubrole as String) {
                return element
            }
            switch AXHelpers.childrenResult(element, runtime: runtime.ax) {
            case .success(let children): queue.append(contentsOf: children)
            case .failure(let error) where error.isDefinitiveAbsence: break
            case .failure: return nil
            }
        }
        return nil
    }

    private static func focused(_ element: AXUIElement, runtime: Runtime) -> Bool? {
        let value: NSNumber? = AXHelpers.getAttribute(
            element,
            kAXFocusedAttribute,
            runtime: runtime.ax
        )
        return value.map { $0.intValue != 0 }
    }

    private static func close(window: AXUIElement, runtime: Runtime) -> Bool {
        func gone() -> Bool {
            guard case .observed(let census) = keyCommandsWindowCensus(runtime: runtime) else {
                return false
            }
            return !census.allWindows.contains { CFEqual($0, window) }
        }
        if gone() { return true }
        guard let button: AXUIElement = AXHelpers.getAttribute(
            window,
            "AXCloseButton",
            runtime: runtime.ax
        ) else { return false }
        guard runtime.ownsGate() else { return false }
        _ = AXHelpers.performAction(button, kAXPressAction, runtime: runtime.ax)
        var cleanup = runtime
        cleanup.isCancelled = { false }
        return poll(runtime: cleanup, deadline: 2.0, { gone() ? true : nil }) != nil
    }

    private static func poll<T>(
        runtime: Runtime,
        deadline: Double,
        _ probe: () -> T?
    ) -> T? {
        let step = 0.2
        var elapsed = 0.0
        while elapsed <= deadline {
            if let value = probe() { return value }
            if runtime.isCancelled() || !runtime.ownsGate() { return nil }
            runtime.sleep(step)
            elapsed += step
        }
        return nil
    }
}
