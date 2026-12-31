import ApplicationServices
import Foundation

/// Low-level wrappers around the macOS Accessibility (AX) API.
/// All functions are synchronous; they block briefly while the AX subsystem responds.
enum AXHelpers {
    struct ReadTiming: Sendable {
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        var pauseBeforeReread: @Sendable () -> Void = { usleep(200_000) }
    }
    @TaskLocal static var readTiming = ReadTiming()

    /// One synchronous preflight or state read. Never share evidence across requests, or
    /// count a synthetic failure from cancellation. A fresh process often misses once (#608).
    final class ReadFailures: @unchecked Sendable {
        private let lock = NSLock()
        private var misses = 0
        var unanswered: Bool { lock.withLock { misses >= 2 } }

        // Redraws can fail immediately with -25204. One second filters that burst
        // while staying below both the 2.5 s app and ~6 s element messaging waits.
        static let slow = Duration.seconds(1)

        func observe<T>(_ read: @autoclosure () -> Result<T, AXStatusError>) -> Result<T, AXStatusError> {
            let now = AXHelpers.readTiming.now
            let start = now()
            let result = read()
            let elapsed = start.duration(to: now())
            lock.withLock {
                guard misses < 2 else { return }
                if case .failure(let error) = result, error.raw == AXError.cannotComplete.rawValue {
                    if elapsed >= Self.slow { misses += 1 }
                } else {
                    misses = 0
                }
            }
            return result
        }
    }

    struct Runtime: @unchecked Sendable {
        let axApp: @Sendable (pid_t) -> AXUIElement
        let attributeValue: @Sendable (AXUIElement, String) -> AnyObject?
        /// Whether AX reports an attribute as settable. This is an observed
        /// claim, not a successful set operation.
        let attributeIsSettable: @Sendable (AXUIElement, String) -> Bool?
        let setAttributeValue: @Sendable (AXUIElement, String, CFTypeRef) -> Bool
        let children: @Sendable (AXUIElement) -> [AXUIElement]
        let performAction: @Sendable (AXUIElement, String) -> Bool
        let childCount: @Sendable (AXUIElement) -> Int?
        /// Enumerates the actions an element advertises without attempting one.
        let actionNames: @Sendable (AXUIElement) -> [String]
        /// Injectable status-preserving action-name seam. `nil` falls back to the ordinary
        /// action reader, whose historical empty result has no status information.
        let actionNamesResult: (@Sendable (AXUIElement) -> Result<[String], AXStatusError>)?
        /// Injectable typed-children seam. `nil` means "use the production read".
        let childrenResult: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXStatusError>)?
        /// Injectable status-preserving attribute seam. `nil` falls back to the ordinary
        /// attribute reader, whose historical `nil` result has no status information.
        let attributeValueResult: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXStatusError>)?
        /// Injectable status-preserving action seam. `nil` retains the historical
        /// Boolean action seam for existing test runtimes that cannot report an
        /// AXError status.
        let performActionResult: (@Sendable (AXUIElement, String) -> Result<Void, AXStatusError>)?
        /// Observation navigation must hit the retained disclosure, not just a coordinate.
        /// Omission refuses; an injected runtime never falls through to native hit testing.
        let elementAtPosition: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXStatusError>)?
        /// One fresh native request on one element; never a cached observation.
        let attributeValuesResult: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXStatusError>)?
        /// Both scalar seams delegate through the helpers and therefore perform
        /// their own fresh Help guard. This is delegation, not stored permission.
        let helpReadsAreGuarded: Bool
        /// Injected AX fixtures have no WindowServer unless supplied by the test.
        var popupWindowsClear: @Sendable (AXUIElement) -> Bool
        /// The cell of a table by column and row. An injected runtime has none unless the test supplies it.
        var tableCell: @Sendable (AXUIElement, Int, Int) -> Result<AXUIElement?, AXStatusError>
        /// One Escape to the only pop-up menu of the element's process, for a menu that took AXCancel and stayed open.
        var escapePopup: @Sendable (AXUIElement) -> Void

        /// Explicit memberwise initializer, replacing the compiler-synthesized one so
        /// `childrenResult` can default to `nil`. Every existing construction that omits
        /// it continues to compile unchanged.
        init(
            axApp: @escaping @Sendable (pid_t) -> AXUIElement,
            attributeValue: @escaping @Sendable (AXUIElement, String) -> AnyObject?,
            attributeIsSettable: @escaping @Sendable (AXUIElement, String) -> Bool? = { _, _ in nil },
            setAttributeValue: @escaping @Sendable (AXUIElement, String, CFTypeRef) -> Bool,
            children: @escaping @Sendable (AXUIElement) -> [AXUIElement],
            performAction: @escaping @Sendable (AXUIElement, String) -> Bool,
            childCount: @escaping @Sendable (AXUIElement) -> Int?,
            actionNames: @escaping @Sendable (AXUIElement) -> [String] = { _ in [] },
            actionNamesResult: (@Sendable (AXUIElement) -> Result<[String], AXStatusError>)? = nil,
            childrenResult: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXStatusError>)? = nil,
            attributeValueResult: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXStatusError>)? = nil,
            performActionResult: (@Sendable (AXUIElement, String) -> Result<Void, AXStatusError>)? = nil,
            elementAtPosition: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXStatusError>)? = nil,
            attributeValuesResult: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXStatusError>)? = nil,
            helpReadsAreGuarded: Bool = false,
            popupWindowsClear: @escaping @Sendable (AXUIElement) -> Bool = { _ in true },
            escapePopup: @escaping @Sendable (AXUIElement) -> Void = { _ in },
            tableCell: @escaping @Sendable (AXUIElement, Int, Int) -> Result<AXUIElement?, AXStatusError> = { _, _, _ in .success(nil) }
        ) {
            self.tableCell = tableCell
            self.axApp = axApp
            self.attributeValue = attributeValue
            self.attributeIsSettable = attributeIsSettable
            self.setAttributeValue = setAttributeValue
            self.children = children
            self.performAction = performAction
            self.childCount = childCount
            self.actionNames = actionNames
            self.actionNamesResult = actionNamesResult
            self.childrenResult = childrenResult
            self.attributeValueResult = attributeValueResult
            self.performActionResult = performActionResult
            self.elementAtPosition = elementAtPosition
            self.attributeValuesResult = attributeValuesResult
            self.helpReadsAreGuarded = helpReadsAreGuarded
            self.popupWindowsClear = popupWindowsClear
            self.escapePopup = escapePopup
        }

        /// #1565 review: the same runtime, except that once the current task is cancelled no
        /// native request is made: reads answer "not read" (nil, empty, or cannotComplete) and
        /// writes answer "not done". Every recursive walker that reads through it therefore stops
        /// issuing requests at its next step, without each walker carrying its own check.
        func stoppingWhenCancelled() -> Runtime {
            stopping(when: { Task.isCancelled })
        }

        /// #1917: the same guard for any stop condition, e.g. an operation's time budget running out.
        func stopping(failures: ReadFailures? = nil, when stop: @escaping @Sendable () -> Bool) -> Runtime {
            let base = self
            let gone = AXStatusError(raw: AXError.cannotComplete.rawValue)
            let attributeValue: @Sendable (AXUIElement, String) -> AnyObject? = {
                guard !stop() else { return nil }
                if let failures, let read = base.attributeValueResult {
                    return try? failures.observe(read($0, $1)).get()
                }
                return base.attributeValue($0, $1)
            }
            let attributeIsSettable: @Sendable (AXUIElement, String) -> Bool? = {
                stop() ? nil : base.attributeIsSettable($0, $1)
            }
            let setAttributeValue: @Sendable (AXUIElement, String, CFTypeRef) -> Bool = {
                stop() ? false : base.setAttributeValue($0, $1, $2)
            }
            let children: @Sendable (AXUIElement) -> [AXUIElement] = { stop() ? [] : base.children($0) }
            let performAction: @Sendable (AXUIElement, String) -> Bool = {
                stop() ? false : base.performAction($0, $1)
            }
            let childCount: @Sendable (AXUIElement) -> Int? = { stop() ? nil : base.childCount($0) }
            let actionNames: @Sendable (AXUIElement) -> [String] = { stop() ? [] : base.actionNames($0) }
            var actionNamesResult: (@Sendable (AXUIElement) -> Result<[String], AXStatusError>)?
            if let read = base.actionNamesResult {
                actionNamesResult = { stop() ? .failure(gone) : read($0) }
            }
            // Always supplied: a nil seam would fall through to the native read unguarded.
            let childrenResult: @Sendable (AXUIElement) -> Result<[AXUIElement], AXStatusError> = {
                guard !stop() else { return .failure(gone) }
                return failures?.observe(AXHelpers.childrenResult($0, runtime: base)) ?? AXHelpers.childrenResult($0, runtime: base)
            }
            var attributeValueResult: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXStatusError>)?
            if let read = base.attributeValueResult {
                attributeValueResult = {
                    guard !stop() else { return .failure(gone) }
                    return failures?.observe(read($0, $1)) ?? read($0, $1)
                }
            }
            var performActionResult: (@Sendable (AXUIElement, String) -> Result<Void, AXStatusError>)?
            if let act = base.performActionResult {
                performActionResult = { stop() ? .failure(gone) : act($0, $1) }
            }
            var elementAtPosition: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXStatusError>)?
            if let read = base.elementAtPosition {
                elementAtPosition = { stop() ? .failure(gone) : read($0, $1) }
            }
            var attributeValuesResult: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXStatusError>)?
            if let read = base.attributeValuesResult {
                attributeValuesResult = {
                    guard !stop() else { return .failure(gone) }
                    return failures?.observe(read($0, $1)) ?? read($0, $1)
                }
            }
            return Runtime(
                axApp: base.axApp, attributeValue: attributeValue, attributeIsSettable: attributeIsSettable,
                setAttributeValue: setAttributeValue, children: children, performAction: performAction,
                childCount: childCount, actionNames: actionNames, actionNamesResult: actionNamesResult,
                childrenResult: childrenResult, attributeValueResult: attributeValueResult,
                performActionResult: performActionResult, elementAtPosition: elementAtPosition,
                attributeValuesResult: attributeValuesResult, helpReadsAreGuarded: base.helpReadsAreGuarded,
                popupWindowsClear: { !stop() && base.popupWindowsClear($0) },
                escapePopup: { if !stop() { base.escapePopup($0) } },
                tableCell: { stop() ? .success(nil) : base.tableCell($0, $1, $2) })
        }

        static let production = Runtime(
            axApp: { pid in
                let element = AXUIElementCreateApplication(pid)
                // Cap per-message AX wait. Default (~6s) stacks across multi-step
                // ops (rename = find+press+set+confirm = 4 messages); under matrix
                // load that exceeded the client's 15s tools/call timeout and
                // stalled the stdio loop. 2.5s/msg keeps worst-case ~10s.
                AXUIElementSetMessagingTimeout(element, 2.5)
                return element
            },
            attributeValue: { element, attribute in
                var value: AnyObject?
                let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                guard result == .success else { return nil }
                #if DEBUG
                LanguageTrace.read(element, attribute, value)
                #endif
                return value
            },
            attributeIsSettable: { element, attribute in
                var isSettable: DarwinBoolean = false
                guard AXUIElementIsAttributeSettable(
                    element,
                    attribute as CFString,
                    &isSettable
                ) == .success else {
                    return nil
                }
                return isSettable.boolValue
            },
            setAttributeValue: { element, attribute, value in
                AXHelpers.trace("set " + attribute, element)
                return AXUIElementSetAttributeValue(element, attribute as CFString, value) == .success
            },
            children: { element in
                var value: AnyObject?
                let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
                guard status == .success, let value else {
                    return []
                }
                return AXHelpers.decodeChildrenArray(value)
            },
            performAction: { element, action in
                AXHelpers.trace(action, element)
                let status = AXUIElementPerformAction(element, action as CFString)
                #if FAULT_TEST_SEAM
                if action == kAXPressAction as String || action == kAXPickAction as String {
                    OperationTraceContext.menuPressReturned()
                }
                #endif
                return status == .success
            },
            childCount: { element in
                var count: CFIndex = 0
                let result = AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count)
                guard result == .success else { return nil }
                return count
            },
            actionNames: { element in
                var names: CFArray?
                guard AXUIElementCopyActionNames(element, &names) == .success,
                      let names,
                      let actions = names as? [String] else {
                    return []
                }
                return actions
            },
            actionNamesResult: { element in
                var names: CFArray?
                let status = AXUIElementCopyActionNames(element, &names)
                guard status == .success else {
                    return .failure(AXStatusError(raw: status.rawValue))
                }
                guard let names, let actions = names as? [String] else {
                    return .success([])
                }
                return .success(actions)
            },
            attributeValueResult: { element, attribute in
                var value: AnyObject?
                let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                guard status == .success else {
                    return .failure(AXStatusError(raw: status.rawValue))
                }
                #if DEBUG
                LanguageTrace.read(element, attribute, value)
                #endif
                return .success(value)
            },
            performActionResult: { element, action in
                AXHelpers.trace(action, element)
                let status = AXUIElementPerformAction(element, action as CFString)
                #if FAULT_TEST_SEAM
                if action == kAXPressAction as String || action == kAXPickAction as String {
                    OperationTraceContext.menuPressReturned()
                }
                #endif
                guard status == .success else {
                    return .failure(AXStatusError(raw: status.rawValue))
                }
                return .success(())
            },
            elementAtPosition: { app, point in
                var element: AXUIElement?
                let status = AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element)
                guard status == .success else { return .failure(AXStatusError(raw: status.rawValue)) }
                return .success(element)
            },
            attributeValuesResult: { element, attributes in
                var values: CFArray?
                let status = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
                guard status == .success else { return .failure(AXStatusError(raw: status.rawValue)) }
                guard let values else { return .failure(AXStatusError(raw: AXError.cannotComplete.rawValue)) }
                #if DEBUG
                LanguageTrace.read(element, attributes, values as [AnyObject])
                #endif
                return .success(values as [AnyObject])
            },
            popupWindowsClear: { owner in
                var pid: pid_t = 0
                guard AXUIElementGetPid(owner, &pid) == .success, pid > 0,
                      let windows = AXLogicProElements.Runtime.liveOnScreenWindowList() else { return false }
                return LogicOnScreenWindows.popupMenuCount(windows, logicPID: pid) == 0
            },
            escapePopup: { owner in
                var pid: pid_t = 0
                guard AXUIElementGetPid(owner, &pid) == .success, pid > 0 else { return }
                AccessibilityChannel.PopupWatch.escape(pid)
            },
            tableCell: { table, column, row in
                var value: AnyObject?
                let status = AXUIElementCopyParameterizedAttributeValue(
                    table, kAXCellForColumnAndRowParameterizedAttribute as CFString, [column, row] as CFArray, &value)
                guard status == .success else { return .failure(AXStatusError(raw: status.rawValue)) }
                guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return .success(nil) }
                return .success((value as! AXUIElement))
            }
        )
    }

    /// The cell of a table by column and row, which needs no row element. A table without an answer has no value.
    static func cell(
        ofTable table: AXUIElement, column: Int, row: Int, runtime: Runtime = .production
    ) -> Result<AXUIElement, AXStatusError> {
        runtime.tableCell(table, column, row).flatMap {
            $0.map(Result.success) ?? .failure(AXStatusError(raw: AXError.noValue.rawValue))
        }
    }

    /// Create an AXUIElement reference for a running application by PID.
    static func axApp(pid: pid_t, runtime: Runtime = .production) -> AXUIElement {
        runtime.axApp(pid)
    }

    /// #1079: reading AXHelp of an element in Logic's tracks area ends an inline rename (measured
    /// 2026-10-02), and the background poll's reads include such reads in more places than the
    /// track walk: a French run lost the rename to the mixer read under way when it opened
    /// (2026-10-03). While a guard is set for the task, every AXHelp read through `getAttribute` or
    /// `getAttributeResult` asks it first. Once its stop answers true the guard refuses that read
    /// and every later one, and records that it stopped, so the caller can discard a reading that
    /// went without some of its help instead of publishing it.
    final class HelpReadGuard: @unchecked Sendable {
        @TaskLocal static var current: HelpReadGuard?

        private let stop: @Sendable () -> Bool
        private let allowHelpReads: Bool
        private let lock = NSLock()
        private var refused = false

        init(allowHelpReads: Bool = true, stop: @escaping @Sendable () -> Bool) {
            self.allowHelpReads = allowHelpReads
            self.stop = stop
        }

        /// An ownership/editing cutoff interrupted this acquisition.
        var stopped: Bool { lock.withLock { refused } }

        /// Whether the next AXHelp read may go ahead. Asks `stop` until it once answers true.
        func permits(delegatingToGuardedRead: Bool = false) -> Bool {
            if stopped { return false }
            // A failure-noting runtime immediately delegates to another helper.
            // Let the innermost helper decide once, immediately before the real
            // read. Deliberate omission still returns here without entering the
            // noting seam or changing its failure provenance.
            if delegatingToGuardedRead && allowHelpReads { return true }
            // Deliberately omitted Help retains the existing unavailable result
            // without latching a cancellation. Its side effects are not a read-only
            // acquisition step; other evidence and guarded cleanup can still run.
            guard stop() else { return allowHelpReads }
            lock.withLock { refused = true }
            return false
        }
    }

    /// Immutable semantic samples for one owned population strip extraction.
    /// Each miss performs an ordinary guarded native Help read. Hits are data,
    /// not another focus-moving read or permission for an action. Independent
    /// strips/bookends get separate samples; standalone consumers never use it.
    final class StripHelpSamples: @unchecked Sendable {
        @TaskLocal static var current: StripHelpSamples?
        private let lock = NSLock()
        private let permitsReadOnlyBoundExtraction: Bool
        private var values: [(AXUIElement, Result<AnyObject?, AXStatusError>)] = []

        init(permitsReadOnlyBoundExtraction: Bool = false) {
            self.permitsReadOnlyBoundExtraction = permitsReadOnlyBoundExtraction
        }

        func read(_ element: AXUIElement, runtime: Runtime) -> Result<AnyObject?, AXStatusError> {
            guard (permitsReadOnlyBoundExtraction
                    || (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil),
                  HelpReadGuard.current?.stopped != true else {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            return lock.withLock {
                if let sample = values.first(where: { CFEqual($0.0, element) }) { return sample.1 }
                let reading: Result<AnyObject?, AXStatusError> = Self.$current.withValue(nil) {
                    AXHelpers.getAttributeResult(element, kAXHelpAttribute as String, runtime: runtime)
                }
                let frozen = reading.map { value -> AnyObject? in
                    // Preserve malformed values and native status; do not bridge
                    // absence to NSNull or retry a failure in another classifier.
                    if let text = value as? String { return text as NSString }
                    return value
                }
                values.append((element, frozen))
                return frozen
            }
        }
    }

    /// Logic puts floating help tags in AXWindows. Only a positive role
    /// read removes a member. Keep malformed payloads intact for callers
    /// that distinguish them from an absent or empty window list.
    private static func productAttribute(_ value: AnyObject, _ attribute: String, runtime: Runtime,
                                         permittingRead: () -> Bool = { true }) -> AnyObject {
        guard attribute == kAXWindowsAttribute as String,
              case .elements(let windows) = decodeElementArray(value) else { return value }
        let kept = productWindows(windows, runtime: runtime, permittingRead: permittingRead)
        return kept.count == windows.count ? value : kept as NSArray
    }

    static func windowRoleReadsAsHelpTag(_ window: AXUIElement, runtime: Runtime) -> Bool {
        let role: Result<String?, AXStatusError> = getAttributeResult(window, kAXRoleAttribute as String, runtime: runtime)
        guard case .success(let value) = role else { return false }
        return value == kAXHelpTagRole as String
    }

    private static func productWindows(_ windows: [AXUIElement], runtime: Runtime,
                                       permittingRead: () -> Bool = { true }) -> [AXUIElement] {
        windows.filter { !permittingRead() || !windowRoleReadsAsHelpTag($0, runtime: runtime) }
    }

    /// Qualification pairs the raw AX entries with window-server frames.
    static func rawWindowsForQualification(_ app: AXUIElement, runtime: Runtime) -> Result<[AXUIElement]?, AXStatusError> {
        let raw = runtime.attributeValueResult?(app, kAXWindowsAttribute as String)
            ?? .success(runtime.attributeValue(app, kAXWindowsAttribute as String))
        return raw.map { value in
            guard case .elements(let windows) = decodeElementArray(value) else { return nil }
            return windows
        }
    }

    /// Get a typed attribute value from an AX element.
    /// Returns nil on any error (element gone, attribute missing, type mismatch).
    static func getAttribute<T>(_ element: AXUIElement, _ attribute: String, runtime: Runtime = .production) -> T? {
        if attribute == kAXHelpAttribute as String, let samples = StripHelpSamples.current {
            guard case .success(let value) = samples.read(element, runtime: runtime) else { return nil }
            return value as? T
        }
        if attribute == kAXHelpAttribute as String, let guardian = HelpReadGuard.current,
           !guardian.permits(delegatingToGuardedRead: runtime.helpReadsAreGuarded) {
            return nil
        }
        guard let value = runtime.attributeValue(element, attribute) else { return nil }
        return productAttribute(value, attribute, runtime: runtime) as? T
    }

    /// Get a typed attribute value without collapsing an AX read failure into `nil`.
    ///
    /// The optional success value still represents an absent or mismatched value. Callers that
    /// need to distinguish a failed observation from an empty value can inspect the `Result`.
    /// Runtimes built before this seam was introduced retain their ordinary best-effort behavior.
    static func getAttributeResult<T>(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: Runtime = .production
    ) -> Result<T?, AXStatusError> {
        if attribute == kAXHelpAttribute as String, let samples = StripHelpSamples.current {
            return samples.read(element, runtime: runtime).map { value in
                guard let value else { return nil }
                return value as? T
            }
        }
        if attribute == kAXHelpAttribute as String, let guardian = HelpReadGuard.current,
           !guardian.permits(delegatingToGuardedRead: runtime.helpReadsAreGuarded) {
            // Not read, which is not the same as read and absent.
            return .failure(AXStatusError(raw: Int32(AXError.cannotComplete.rawValue)))
        }
        if let read = runtime.attributeValueResult {
            // Cast only a value that is actually there. Casting `Optional.none` to `AnyObject`
            // bridges it to NSNull, so an absent attribute would come back as a present-but-
            // malformed value — and a reader that fails closed on malformed values would report a
            // blocking sheet on a window that has none.
            return read(element, attribute).map { value in
                guard let value else { return nil }
                return productAttribute(value, attribute, runtime: runtime) as? T
            }
        }
        return .success(runtime.attributeValue(element, attribute).flatMap { productAttribute($0, attribute, runtime: runtime) as? T })
    }

    /// Preserve each requested position and its native status. AXHelp is intentionally
    /// forbidden: it must continue through its existing per-read ownership/editing guard.
    static func getNonHelpAttributes(
        _ element: AXUIElement, _ attributes: [String], runtime: Runtime = .production,
        permittingRead: () -> Bool = { true }
    ) -> [Result<AnyObject?, AXStatusError>] {
        func failures(_ error: AXStatusError) -> [Result<AnyObject?, AXStatusError>] {
            attributes.map { _ in .failure(error) }
        }
        let unavailable = AXStatusError(raw: AXError.cannotComplete.rawValue)
        guard !attributes.contains(kAXHelpAttribute as String) else {
            return failures(AXStatusError(raw: AXError.illegalArgument.rawValue))
        }
        guard permittingRead() else { return failures(unavailable) }
        guard let batch = runtime.attributeValuesResult else {
            return attributes.map { attribute in
                guard permittingRead() else { return .failure(unavailable) }
                return getAttributeResult(element, attribute, runtime: runtime) as Result<AnyObject?, AXStatusError>
            }
        }
        switch batch(element, attributes) {
        case .failure(let error): return failures(error)
        case .success(let values):
            guard permittingRead(), values.count == attributes.count else { return failures(unavailable) }
            return zip(attributes, values).map { attribute, value in
                guard permittingRead() else { return .failure(unavailable) }
                if CFGetTypeID(value) == CFNullGetTypeID() {
                    // The native API may return CFNull instead of an error. Only an
                    // actual individual status read can establish definitive absence.
                    return getAttributeResult(element, attribute, runtime: runtime) as Result<AnyObject?, AXStatusError>
                }
                if CFGetTypeID(value) == AXValueGetTypeID() {
                    let wrapped = unsafeBitCast(value, to: AXValue.self)
                    if AXValueGetType(wrapped) == .axError {
                        var error = AXError.success
                        guard AXValueGetValue(wrapped, .axError, &error), error != .success else {
                            return .failure(unavailable)
                        }
                        return .failure(AXStatusError(raw: error.rawValue))
                    }
                }
                return .success(productAttribute(value, attribute, runtime: runtime, permittingRead: permittingRead))
            }
        }
    }

    /// The raw shape of an AX attribute that vends a collection of UI elements.
    ///
    /// `AXWindows` is a Core Foundation array at the AX boundary. Asking the
    /// generic typed helper for `[AXUIElement]` makes a second Swift-bridging
    /// assertion after the AX API has already returned a successful CFArray.
    /// Keep that representation boundary explicit for safety-critical scans:
    /// an absent payload, a non-array payload, and a decodable element list are
    /// three different observations.
    enum AXUIElementArrayRead {
        case elements([AXUIElement])
        case absent
        case malformed
    }

    /// Read a CFArray-backed AX attribute without requiring Swift to bridge it
    /// through `as? [AXUIElement]`. This deliberately reads the raw optional
    /// first, so the `Optional.none as AnyObject == NSNull` trap cannot turn an
    /// absent attribute into a present malformed value.
    static func getAXUIElementArrayRead(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: Runtime = .production
    ) -> Result<AXUIElementArrayRead, AXStatusError> {
        let raw = runtime.attributeValueResult?(element, attribute) ?? .success(runtime.attributeValue(element, attribute))
        return raw.map { value in
            let decoded = decodeElementArray(value)
            guard attribute == kAXWindowsAttribute as String, case .elements(let windows) = decoded else { return decoded }
            return .elements(productWindows(windows, runtime: runtime))
        }
    }

    private static func decodeElementArray(_ value: AnyObject?) -> AXUIElementArrayRead {
        guard let value else { return .absent }
        guard CFGetTypeID(value) == CFArrayGetTypeID() else { return .malformed }
        // A member that is not an AXUIElement is a malformed payload, not an
        // element to decode (decodeChildrenArray bit-casts blindly).
        let array = unsafeDowncast(value, to: CFArray.self)
        for index in 0..<CFArrayGetCount(array) {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(array, index), to: CFTypeRef.self)
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return .malformed }
        }
        return .elements(decodeChildrenArray(value))
    }

    /// Set an attribute value on an AX element.
    /// Returns true on success, false on error.
    @discardableResult
    static func setAttribute(
        _ element: AXUIElement,
        _ attribute: String,
        _ value: CFTypeRef,
        runtime: Runtime = .production
    ) -> Bool {
        guard OperationTraceContext.admitPhysicalEffect() else { return false }
        return runtime.setAttributeValue(element, attribute, value)
    }

    /// Read AX's claim about whether an attribute is settable without
    /// attempting to change it. A failed status remains unknown (`nil`).
    static func isAttributeSettable(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: Runtime = .production
    ) -> Bool? {
        runtime.attributeIsSettable(element, attribute)
    }

    /// Get the children of an AX element.
    static func getChildren(_ element: AXUIElement, runtime: Runtime = .production) -> [AXUIElement] {
        runtime.children(element)
    }

    /// Typed AX read failure. `raw` carries an `AXError` only when `source` is
    /// `.axStatus`; callers that serialize diagnostics use `diagnosticLabel` so
    /// malformed values are never presented as invented AX status codes.
    struct AXStatusError: Error, Sendable, Equatable {
        enum Source: Sendable, Equatable {
            case axStatus
            case malformedChildren
            case malformedAttribute
            case uniqueNodeBudgetExceeded
        }

        let raw: Int32
        let source: Source

        init(raw: Int32) {
            self.raw = raw
            self.source = .axStatus
        }

        private init(raw: Int32, source: Source) {
            self.raw = raw
            self.source = source
        }

        /// A successful `AXChildren` read with a non-array payload did not
        /// establish that the element has no children. The private sentinel keeps
        /// existing raw-status call sites source-compatible; diagnostics expose
        /// `malformed_children`, never the sentinel value.
        static let malformedChildren = AXStatusError(
            raw: Int32.min,
            source: .malformedChildren
        )

        /// A successful attribute read whose value cannot establish the typed
        /// fact the caller needs. This is deliberately distinct from an AX
        /// status: a malformed `AXModal` payload has not said "false".
        static let malformedAttribute = AXStatusError(
            raw: Int32.min + 1,
            source: .malformedAttribute
        )

        /// #1565: a complete census refused because it met more distinct elements than its budget.
        /// Not an AX status; it says the walk was stopped, never that the tree ended.
        static let uniqueNodeBudgetExceeded = AXStatusError(
            raw: Int32.min + 2,
            source: .uniqueNodeBudgetExceeded
        )

        var diagnosticLabel: String {
            switch source {
            case .axStatus: return "\(raw)"
            case .malformedChildren: return "malformed_children"
            case .malformedAttribute: return "malformed_attribute"
            case .uniqueNodeBudgetExceeded: return "unique_node_budget_exceeded"
            }
        }

        /// Two AX statuses are ANSWERS, not failures. `attributeUnsupported` (-25205) means the
        /// element does not vend that attribute at all, and `noValue` (-25212) means it has none —
        /// which is exactly what a childless node or a table without `AXRows` reports. Measured on
        /// Logic 12.3, treating either as a failed read makes a status-preserving traversal answer
        /// "unreadable" for a tree it can plainly see, because a real AX tree is full of both.
        /// Everything else — cannot-complete, invalid element, API disabled — really is a failure.
        ///
        /// This lives here, on the status itself, because the distinction was independently
        /// rediscovered in two channels and got it wrong the second time.
        var isDefinitiveAbsence: Bool {
            raw == AXError.attributeUnsupported.rawValue || raw == AXError.noValue.rawValue
        }

        /// AX can return any of these while Logic is rebuilding an otherwise still-bound
        /// element tree. A post-write settle poll must discard the entire observation and try a
        /// fresh one within its existing budget. `failure` (-25200) is a failed read, not an
        /// answer of absence: it retires that poll, not the operation. This deliberately
        /// excludes `apiDisabled`: that reports a disabled accessibility API, not a short-lived
        /// rebuild state, so retrying it would only obscure the real failure.
        var isTransientDuringRebuild: Bool {
            raw == AXError.failure.rawValue
                || raw == AXError.cannotComplete.rawValue
                || raw == AXError.invalidUIElement.rawValue
        }

        /// The spelling of an AXError constant, when `raw` is one of Apple's defined values.
        /// Keep the raw number alongside this label at an exposure boundary: the number is the
        /// actual status returned by AX, while the label makes a live receipt actionable without
        /// asking the caller to reverse-map the code.
        var symbolicName: String? {
            switch raw {
            case AXError.success.rawValue: return "success"
            case AXError.failure.rawValue: return "failure"
            case AXError.illegalArgument.rawValue: return "illegalArgument"
            case AXError.invalidUIElement.rawValue: return "invalidUIElement"
            case AXError.invalidUIElementObserver.rawValue: return "invalidUIElementObserver"
            case AXError.cannotComplete.rawValue: return "cannotComplete"
            case AXError.attributeUnsupported.rawValue: return "attributeUnsupported"
            case AXError.actionUnsupported.rawValue: return "actionUnsupported"
            case AXError.notificationUnsupported.rawValue: return "notificationUnsupported"
            case AXError.notImplemented.rawValue: return "notImplemented"
            case AXError.notificationAlreadyRegistered.rawValue: return "notificationAlreadyRegistered"
            case AXError.notificationNotRegistered.rawValue: return "notificationNotRegistered"
            case AXError.apiDisabled.rawValue: return "apiDisabled"
            case AXError.noValue.rawValue: return "noValue"
            case AXError.parameterizedAttributeUnsupported.rawValue:
                return "parameterizedAttributeUnsupported"
            case AXError.notEnoughPrecision.rawValue: return "notEnoughPrecision"
            default: return nil
            }
        }
    }

    /// Why a direct AX action was not accepted. Production preserves the raw
    /// AXError; older Boolean-only test seams honestly report that no status was
    /// available instead of inventing one.
    enum AXActionError: Error, Sendable, Equatable {
        case status(AXStatusError)
        case statusUnavailable

        var diagnosticLabel: String {
            switch self {
            case .status(let error): return "ax_\(error.diagnosticLabel)"
            case .statusUnavailable: return "status_unavailable"
            }
        }

    }

    /// Pure projection of an AX read outcome into a typed result.
    ///
    /// Nothing is fabricated in either direction: a non-success status keeps its own raw
    /// value rather than collapsing to a single code, and a successful read never invents
    /// a status. An absent children value (`nil`) is an empty success. A malformed
    /// non-`CFArray` value is *not* empty: it is an unreadable tree, because callers
    /// that prove absence must not treat an undecodable subtree as visited.
    static func projectChildrenStatus(
        _ status: AXError,
        _ value: AnyObject?
    ) -> Result<[AXUIElement], AXStatusError> {
        guard status == .success else {
            return .failure(AXStatusError(raw: status.rawValue))
        }
        guard let value else { return .success([]) }
        guard CFGetTypeID(value) == CFArrayGetTypeID() else {
            return .failure(.malformedChildren)
        }
        let children = unsafeDowncast(value, to: CFArray.self)
        for index in 0..<CFArrayGetCount(children) {
            let item = unsafeBitCast(CFArrayGetValueAtIndex(children, index), to: CFTypeRef.self)
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else {
                return .failure(.malformedChildren)
            }
        }
        return .success(decodeChildrenArray(value))
    }

    /// Read an element's children, preserving a non-success AX status as a typed error
    /// instead of flattening it to an empty array the way `getChildren` does.
    static func childrenResult(
        _ element: AXUIElement,
        runtime: Runtime = .production
    ) -> Result<[AXUIElement], AXStatusError> {
        if let injected = runtime.childrenResult {
            return injected(element)
        }
        var value: AnyObject?
        let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        return projectChildrenStatus(status, value)
    }

    /// Decode a raw `kAXChildrenAttribute` value into `[AXUIElement]`, guarding
    /// the `CFArray` downcast (H-6 parity with getPosition/getSize). A malformed
    /// or mocked children attribute that is NOT a CFArray would make
    /// `unsafeDowncast` undefined behavior (process crash); this returns an empty
    /// list instead. Extracted from the production `children` closure so the
    /// guard is unit-testable without a live AX element.
    static func decodeChildrenArray(_ value: AnyObject) -> [AXUIElement] {
        guard CFGetTypeID(value) == CFArrayGetTypeID() else { return [] }
        let children = unsafeDowncast(value, to: CFArray.self)
        var collected: [AXUIElement] = []
        for i in 0..<CFArrayGetCount(children) {
            let ptr = CFArrayGetValueAtIndex(children, i)
            let child = unsafeBitCast(ptr, to: AXUIElement.self)
            collected.append(child)
        }
        return collected
    }

    /// Perform a named action on an AX element (e.g. kAXPressAction).
    /// Returns true on success.
    @discardableResult
    static func performAction(_ element: AXUIElement, _ action: String, runtime: Runtime = .production) -> Bool {
        guard OperationTraceContext.admitPhysicalEffect() else { return false }
        return runtime.performAction(element, action)
    }

    /// Perform a named action without discarding the AXError reported by the
    /// production API. This is deliberately separate from the legacy Boolean
    /// wrapper so existing callers retain their behavior while safety-critical
    /// reconciliation can surface element-staleness diagnostics.
    /// With LOG_LEVEL=debug, one line for every press, write and activation: what raised Logic or moved the focus.
    static func trace(_ what: String, _ element: AXUIElement? = nil) {
        guard Log.minLevel == .debug else { return }
        func text(_ key: String) -> String? {
            var value: AnyObject?
            guard let element, AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
            return value as? String
        }
        let name = [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute].compactMap { text($0 as String) }.first { !$0.isEmpty }
        Log.debug("action \(what) \(text(kAXRoleAttribute as String) ?? "") \(name ?? "")", subsystem: "ax")
    }

    static func performActionResult(
        _ element: AXUIElement,
        _ action: String,
        runtime: Runtime = .production,
        onAdmission: () -> Void = {}
    ) -> Result<Void, AXActionError> {
        guard OperationTraceContext.admitPhysicalEffect() else { return .failure(.statusUnavailable) }
        onAdmission()
        if let perform = runtime.performActionResult {
            return perform(element, action).mapError(AXActionError.status)
        }
        return runtime.performAction(element, action)
            ? .success(())
            : .failure(.statusUnavailable)
    }

    /// AXPress on a control that opens a menu. Logic answers it only when the messaging time runs out (-25204),
    /// while the menu is there after 0.06 s and stays (LB-213): the ordinary wait cost a session inspection 9 of
    /// 32 s. The answer says nothing about the menu either way; the caller looks for it.
    static func pressOpeningMenu(_ element: AXUIElement, runtime: Runtime = .production) -> Result<Void, AXActionError> {
        AXUIElementSetMessagingTimeout(element, 0.25)
        defer { AXUIElementSetMessagingTimeout(element, 0) }
        return performActionResult(element, kAXPressAction as String, runtime: runtime)
    }

    /// Enumerate the named actions that an element currently advertises.
    static func getActionNames(_ element: AXUIElement, runtime: Runtime = .production) -> [String] {
        runtime.actionNames(element)
    }

    /// Enumerate action names without flattening an AX read failure into an empty action list.
    static func getActionNamesResult(
        _ element: AXUIElement,
        runtime: Runtime = .production
    ) -> Result<[String], AXStatusError> {
        if let read = runtime.actionNamesResult {
            return read(element)
        }
        return .success(runtime.actionNames(element))
    }

    /// Get the role string of an element (e.g. "AXButton", "AXSlider").
    static func getRole(_ element: AXUIElement, runtime: Runtime = .production) -> String? {
        getAttribute(element, kAXRoleAttribute, runtime: runtime)
    }

    /// Get the title of an element.
    static func getTitle(_ element: AXUIElement, runtime: Runtime = .production) -> String? {
        getAttribute(element, kAXTitleAttribute, runtime: runtime)
    }

    /// Get the identifier of an element.
    static func getIdentifier(_ element: AXUIElement, runtime: Runtime = .production) -> String? {
        getAttribute(element, kAXIdentifierAttribute, runtime: runtime)
    }

    // Only pure searches opt in. A caller that owns UI must be able to find it again.
    @TaskLocal static var searchEndsWithRequest = false

    static func deadlineSearch<T>(_ read: () throws -> T) rethrows -> T {
        try $searchEndsWithRequest.withValue(true, operation: read)
    }

    static var requestDeadlineReached: Bool {
        OperationTraceContext.current?.deadline.map { ContinuousClock.now >= $0 } ?? false
    }

    static var walkStopped: Bool { searchEndsWithRequest && requestDeadlineReached }

    // Cancellation belongs to the caller's pre-write decision, never to tree traversal.
    static var controlLookupStopped: Bool {
        requestDeadlineReached || BlockingWork.isCancelled || OperationTraceContext.current?.cancellationRequested() == true
    }

    /// Find a child element matching optional criteria.
    /// Searches direct children only (not recursive) for performance.
    static func findChild(
        of element: AXUIElement,
        role: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        runtime: Runtime = .production
    ) -> AXUIElement? {
        guard !walkStopped else { return nil }
        let children = getChildren(element, runtime: runtime)
        for child in children {
            guard !walkStopped else { return nil }
            if let role, getRole(child, runtime: runtime) != role { continue }
            if let title {
                guard !walkStopped else { return nil }
                if getTitle(child, runtime: runtime) != title { continue }
            }
            if let identifier {
                guard !walkStopped else { return nil }
                if getIdentifier(child, runtime: runtime) != identifier { continue }
            }
            return walkStopped ? nil : child
        }
        return nil
    }

    /// Recursive version of findChild. Searches the entire subtree via DFS.
    /// Use sparingly — deep trees can be slow.
    static func findDescendant(
        of element: AXUIElement,
        role: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        maxDepth: Int = 10,
        outsideContentTables: Bool = false,
        runtime: Runtime = .production,
        observingRole: (AXUIElement, String?) -> Void = { _, _ in },
        observingChildren: (AXUIElement, [AXUIElement]) -> Void = { _, _ in }
    ) -> AXUIElement? {
        guard maxDepth > 0, !walkStopped else { return nil }
        let children = getChildren(element, runtime: runtime)
        observingChildren(element, children)
        for child in children {
            guard !walkStopped else { return nil }
            let roleMatch: Bool
            var observedRole: String?
            if let role {
                observedRole = getRole(child, runtime: runtime)
                observingRole(child, observedRole)
                roleMatch = observedRole == role
            } else {
                if outsideContentTables { observedRole = getRole(child, runtime: runtime) }
                roleMatch = true
            }
            if roleMatch,
               title == nil || (!walkStopped && getTitle(child, runtime: runtime) == title),
               identifier == nil || (!walkStopped && getIdentifier(child, runtime: runtime) == identifier) {
                return walkStopped ? nil : child
            }
            if outsideContentTables, let observedRole, contentTableRoles.contains(observedRole) { continue }
            if let found = findDescendant(
                of: child, role: role, title: title, identifier: identifier,
                maxDepth: maxDepth - 1, outsideContentTables: outsideContentTables, runtime: runtime,
                observingRole: observingRole, observingChildren: observingChildren
            ) {
                return found
            }
        }
        return nil
    }

    enum LandmarkMatch { case exact, possible, foreign, none }

    struct LandmarkRead {
        var element: AXUIElement?
        var visited = 0
        /// Descriptions met on the way, for a refusal that has to say what was there.
        var descriptions: [String] = []
        /// The last element that did not answer.
        var failure: AXStatusError?
    }

    /// Finds an area of a window by what it says of itself (track content, track rail, Mixer).
    ///
    /// Logic can replace elements while a program walks through its window, and an element fetched before the walk is then
    /// dead after it (measured for the Tempo List, LB-251; presumed for the tracks of #2075). So each element is judged when it is visited, the first exact match ends the
    /// search, and a `foreign` area is not entered: with the Mixer shown nothing walks its strips to find the tracks.
    /// A `possible` match counts only when no exact one exists; it was held across the rest of the walk, so it is
    /// fetched again when it no longer answers. One further search is made when elements died on the way.
    static func landmark(
        in root: AXUIElement, role wanted: String, maxDepth: Int, runtime: Runtime = .production,
        judging judge: (AXUIElement, String?) -> LandmarkMatch
    ) -> LandmarkRead {
        let attributes = [kAXRoleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute] as [String]
        func search(acceptingPossible: Bool) -> LandmarkRead {
            var read = LandmarkRead(), possible: AXUIElement?
            func visit(_ element: AXUIElement, _ depth: Int) {
                guard read.element == nil, !walkStopped else { return }
                let batch = runtime.attributeValuesResult == nil ? nil : getNonHelpAttributes(element, attributes, runtime: runtime)
                func text(_ index: Int) -> String? {
                    if let batch, case .success(let value) = batch[index] { return value as? String }
                    let single: Result<String?, AXStatusError> = getAttributeResult(element, attributes[index], runtime: runtime)
                    switch single {
                    case .success(let value): return value
                    case .failure(let error):
                        if !error.isDefinitiveAbsence { read.failure = error }
                        return nil
                    }
                }
                let role = text(0)
                if role == wanted, depth > 0 {
                    read.visited += 1
                    let description = text(1)
                    if let description, !description.isEmpty { read.descriptions.append(description) }
                    switch judge(element, description) {
                    case .exact: read.element = element; return
                    case .foreign: return
                    case .possible:
                        if acceptingPossible { read.element = element; return }
                        if possible == nil { possible = element }
                    case .none: break
                    }
                }
                if let role, contentTableRoles.contains(role) { return }
                guard depth < maxDepth else { return }
                let children: [AXUIElement]
                if let batch, case .success(let value) = batch[2],
                   case .success(let projected) = projectChildrenStatus(.success, value) {
                    children = projected
                } else {
                    switch childrenResult(element, runtime: runtime) {
                    case .success(let fetched): children = fetched
                    case .failure(let error):
                        if !error.isDefinitiveAbsence { read.failure = error }
                        return
                    }
                }
                for child in children { visit(child, depth + 1) }
            }
            visit(root, 0)
            if read.element == nil { read.element = possible }
            if walkStopped { read.element = nil }
            return read
        }
        let first = search(acceptingPossible: false)
        if let element = first.element {
            if answers(element, runtime: runtime) || walkStopped { return first }
            return search(acceptingPossible: true)
        }
        return first.failure == nil || walkStopped ? first : search(acceptingPossible: false)
    }

    /// False only for an element that says itself that it is gone.
    static func answers(_ element: AXUIElement, runtime: Runtime = .production) -> Bool {
        let role: Result<String?, AXStatusError> = getAttributeResult(element, kAXRoleAttribute as String, runtime: runtime)
        guard case .failure(let error) = role else { return true }
        return error.raw != AXError.invalidUIElement.rawValue
    }

    /// One match, and how many there were. The counting form of `findDescendant`.
    ///
    /// `findDescendant` returns whatever the traversal reaches first and says nothing about the
    /// rest. When it is right, nothing records that it was right for a reason rather than by luck,
    /// and that silence is the defect — not the choosing. `AXLocalePolicy.censusDescendant` is the
    /// same contract for lookups that match a localized `LabelSet`; this is the one for lookups
    /// that match `role` / `title` / `identifier` exactly.
    ///
    /// They are deliberately NOT one function. A `LabelSet` is a set of human-facing labels in
    /// whatever language Logic is running in; an `AXIdentifier` is a stable non-localized name.
    /// Expressing one as the other would put a locale question and an identity question behind the
    /// same parameter, and the first bug from that would be a lookup that "works in English".
    ///
    /// The count includes matches nested inside other matches, because that is the set
    /// `findDescendant` could have returned. It stops descending into a match only by virtue of
    /// having returned it; had the outer node not matched, the walk would have gone in. Counting
    /// only the outermost would report `1` for a tree the original could resolve two ways.
    struct Census {
        let element: AXUIElement?
        let candidates: Int
        /// Every element that matched, in traversal order.
        ///
        /// #628 asks for two things when a lookup is ambiguous: that it REFUSE, and that the
        /// candidates be NAMED. The count alone delivers the first and not the second -- "2
        /// matched" tells the person holding the failure nothing about which two, so they cannot
        /// tell a genuinely ambiguous tree from a selector that is one word too broad.
        ///
        /// The matches were already computed and then thrown away. Keeping the references costs
        /// nothing; READING them costs an AX round trip each, which is why `names(runtime:)` is a
        /// method and not a stored property -- the ambiguous path can afford it and the
        /// overwhelmingly common one-match path never pays.
        let matches: [AXUIElement]

        /// `matches` is deliberately NOT defaulted. A future construction site that forgot it would
        /// compile and then report zero names for a real ambiguity — a silent downgrade back to
        /// exactly the count-only refusal this issue exists to remove. Let it fail to build instead.
        init(element: AXUIElement?, candidates: Int, matches: [AXUIElement]) {
            self.element = element
            self.candidates = candidates
            self.matches = matches
        }

        /// Exactly one match: the only case where the result is identified rather than merely found.
        var isUnambiguous: Bool { candidates == 1 }

        /// What each candidate calls itself, for a refusal that a reader can act on.
        ///
        /// An element with no description, title, or identifier yields `"<unnamed \(role)>"` rather
        /// than an empty string: three anonymous groups must not print as `["", "", ""]`, which
        /// reads as a bug in this function rather than as a fact about the tree.
        func names(runtime: Runtime = .production) -> [String] {
            matches.map { element in
                // `??` falls through on NIL ONLY, and AX hands back present-but-empty strings all
                // the time. Written as a `??` chain, an element with `description == ""` and
                // `title == "Mixer"` stopped at the empty description and reported
                // `<unnamed AXGroup>` -- the fallback existed and could not be reached. A
                // whitespace-only description was worse: it passed `!isEmpty` and became the name,
                // which is the blank this placeholder exists to prevent.
                //
                // So each attribute is tested for CONTENT, not for presence.
                for attribute in [kAXDescriptionAttribute, kAXTitleAttribute, kAXIdentifierAttribute] {
                    let value = AXHelpers.getAttribute(element, attribute, runtime: runtime) ?? ""
                    if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return value
                    }
                }
                return "<unnamed \(AXHelpers.getRole(element, runtime: runtime) ?? "element")>"
            }
        }
    }

    /// Per-acquisition identity, using AX's CF equality rather than wrapper addresses. Retain the
    /// elements and resolve hash collisions with CFEqual; a second wrapper can name the same node.
    struct ElementIdentitySet {
        private var buckets: [CFHashCode: [AXUIElement]] = [:]
        private(set) var count = 0

        func contains(_ element: AXUIElement) -> Bool {
            buckets[CFHash(element)]?.contains(where: { CFEqual($0, element) }) == true
        }

        @discardableResult mutating func insert(_ element: AXUIElement) -> Bool {
            let hash = CFHash(element)
            guard buckets[hash]?.contains(where: { CFEqual($0, element) }) != true else { return false }
            buckets[hash, default: []].append(element)
            count += 1
            return true
        }
    }

    /// #1565, measured on Logic 13.0 (2026-12-07): Logic's Browser puts an AXTable of thousands of
    /// rows in the arrange window, and whole-window searches that walked it ran past the resource
    /// deadline. One rule for every broad search whose target is window chrome (the Control Bar,
    /// the Mixer area, the track rail; `outsideContentTables` in the searches here): read a table's or
    /// outline's role, but do not walk inside it. A caller whose
    /// target can live inside a table must not use this rule.
    static let contentTableRoles: Set<String> = [kAXTableRole as String, kAXOutlineRole as String]

    /// #1565: why a complete census stopped, so a timed read can name the cause instead of a bare
    /// `completed: false`. `attribute` is the AX attribute whose read failed (or the bound that
    /// was hit); `error` is `AXStatusError.diagnosticLabel`; `role`/`subrole` are read only on this
    /// path and stay nil when unreadable; `depth` is 1 for the root's children.
    struct CensusAbort: @unchecked Sendable {
        let attribute: String
        let error: String
        let role: String?
        let subrole: String?
        let depth: Int
        /// The element the pass stopped on, and the edge that led to it (#1565 review): the
        /// parent and the element's index in the parent's AXChildren. Nil when the stop was at
        /// the root itself.
        var element: AXUIElement? = nil
        var parent: AXUIElement? = nil
        var childIndex: Int? = nil
        /// #1677 review (CB-03): the walk's own path from the root to `element`, each step the
        /// element entered and its index in its parent's AXChildren. Empty at the root.
        var trail: [(element: AXUIElement, index: Int)] = []

        func following(_ trail: [(element: AXUIElement, index: Int)]) -> CensusAbort {
            var copy = self
            copy.trail = trail
            return copy
        }

        func at(_ element: AXUIElement?, parent: AXUIElement?, index: Int?) -> CensusAbort {
            var copy = self
            copy.element = element; copy.parent = parent; copy.childIndex = index
            return copy
        }
    }

    /// Best-effort role/subrole of an element a census is about to refuse on. Diagnostic only.
    static func abortDiagnostic(
        _ element: AXUIElement, attribute: String, error: AXStatusError, depth: Int,
        knownRole: String? = nil, runtime: Runtime, permittingRead: () -> Bool
    ) -> CensusAbort {
        var role = knownRole
        var subrole: String?
        if role == nil, permittingRead(),
           case .success(let value) = (getAttributeResult(element, kAXRoleAttribute as String, runtime: runtime)
               as Result<String?, AXStatusError>) { role = value }
        if permittingRead(),
           case .success(let value) = (getAttributeResult(element, kAXSubroleAttribute as String, runtime: runtime)
               as Result<String?, AXStatusError>) { subrole = value }
        return CensusAbort(attribute: attribute, error: error.diagnosticLabel, role: role, subrole: subrole, depth: depth)
            .at(element, parent: nil, index: nil)
    }

    /// Every match, with the count, so a caller can refuse ambiguity instead of inheriting traversal
    /// order. Additive on purpose: `findDescendant` keeps its behaviour, and adoption is counted by
    /// `Scripts/check-ax-locator-census.py` rather than forced — flipping every call site at once
    /// turns a census into a wall of red, and the move after that is somebody deleting the check.
    static func censusDescendant(
        of element: AXUIElement,
        role: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        maxDepth: Int = 10,
        runtime: Runtime = .production
    ) -> Census {
        var hits: [AXUIElement] = []
        collectMatching(of: element, role: role, title: title, identifier: identifier,
                        maxDepth: maxDepth, runtime: runtime, into: &hits)
        if walkStopped { hits.removeAll() }
        return Census(element: hits.count == 1 ? hits[0] : nil, candidates: hits.count, matches: hits)
    }

    /// Status-preserving counterpart to `censusDescendant`.
    ///
    /// The historical census intentionally keeps its best-effort contract for
    /// its many existing callers: a failed AX read contributes no match. A
    /// caller using a census as write authority cannot make that tradeoff,
    /// because an unreadable competing candidate is not evidence that it is
    /// absent. This additive form reports the first non-absence AX failure
    /// instead. `attributeUnsupported` and `noValue` remain an ordinary
    /// missing role/title/identifier or child list.
    static func censusDescendantResult(
        of element: AXUIElement,
        role: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        maxDepth: Int = 10,
        runtime: Runtime = .production,
        requiresCompleteTraversal: Bool = false,
        batchingRoleAndChildren: Bool = false,
        deduplicatingElements: Bool = false,
        alsoMatching: Set<String> = [],
        terminalRoles: Set<String> = [],
        leafRoles: Set<String> = [],
        readingAbortDetail: Bool = false,
        permittingRead callerPermitsRead: () -> Bool = { true },
        observingRole: (AXUIElement, String?) -> Void = { _, _ in },
        observingChildren: (AXUIElement, [AXUIElement]) -> Void = { _, _ in },
        observingAbort: (CensusAbort) -> Void = { _ in }
    ) -> Result<Census, AXStatusError> {
        func permittingRead() -> Bool { !walkStopped && callerPermitsRead() }
        guard !walkStopped else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
        var hits: [AXUIElement] = []
        // #1565: opt in for complete Control Bar censuses only. A depth-limited reader must
        // still expand an alias reached later by a shallower path, so it keeps its old behavior.
        // The root is not its own descendant, even through a cycle.
        var visited: ElementIdentitySet? = deduplicatingElements && requiresCompleteTraversal
            ? ElementIdentitySet() : nil
        visited?.insert(element)
        if batchingRoleAndChildren, let role,
           title == nil, identifier == nil, runtime.attributeValuesResult != nil {
            // Only explicit callers opt in to fresh metadata batching.
            // Keep their existing complete or depth-limited traversal semantics.
            // No Help, previous traversal or cached ownership is reused.
            if maxDepth <= 0, !requiresCompleteTraversal {
                return .success(Census(element: nil, candidates: 0, matches: []))
            }
            guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            let rootChildren: [AXUIElement]
            switch childrenResult(element, runtime: runtime) {
            case .success(let children): rootChildren = children
            case .failure(let error) where error.isDefinitiveAbsence: rootChildren = []
            case .failure(let error):
                if requiresCompleteTraversal {
                    observingAbort(CensusAbort(attribute: kAXChildrenAttribute as String, error: error.diagnosticLabel,
                        role: nil, subrole: nil, depth: 0).at(element, parent: nil, index: nil))
                }
                return .failure(error)
            }
            guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            observingChildren(element, rootChildren)
            var trail: [(element: AXUIElement, index: Int)] = []
            func visit(_ children: [AXUIElement], parent: AXUIElement, remaining: Int) -> Result<Void, AXStatusError> {
                guard remaining > 0 else {
                    for (index, child) in children.enumerated() {
                        guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                        guard visited?.contains(child) == true else {
                            if requiresCompleteTraversal {
                                observingAbort(CensusAbort(attribute: "depth_bound", error: "unvisited_descendant",
                                    role: nil, subrole: nil, depth: maxDepth + 1).at(child, parent: parent, index: index)
                                    .following(trail + [(child, index)]))
                            }
                            return .failure(.init(raw: AXError.cannotComplete.rawValue))
                        }
                    }
                    return .success(())
                }
                for (index, child) in children.enumerated() {
                    if visited?.insert(child) == false {
                        guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                        continue
                    }
                    trail.append((child, index))
                    defer { trail.removeLast() }
                    let readsChildren = requiresCompleteTraversal || remaining > 1
                    let depth = maxDepth - remaining + 1
                    let observes = requiresCompleteTraversal
                    func refuse(_ attribute: String, _ error: AXStatusError, knownRole: String?) -> Result<Void, AXStatusError> {
                        // Only an opted-in reader spends two more reads on role/subrole; the
                        // default census reports what it already holds and reads nothing more.
                        if observes && readingAbortDetail {
                            observingAbort(abortDiagnostic(child, attribute: attribute, error: error, depth: depth,
                                knownRole: knownRole, runtime: runtime, permittingRead: permittingRead)
                                .at(child, parent: parent, index: index).following(trail))
                        } else if observes {
                            observingAbort(CensusAbort(attribute: attribute, error: error.diagnosticLabel,
                                role: knownRole, subrole: nil, depth: depth).at(child, parent: parent, index: index)
                                .following(trail))
                        }
                        return .failure(error)
                    }
                    let reads: [Result<AnyObject?, AXStatusError>]
                    if readsChildren, !leafRoles.isEmpty {
                        // #1565 review: the role decides whether the children are asked for at
                        // all, so a table's or outline's AXChildren is never requested.
                        let roleRead = getNonHelpAttributes(child, [kAXRoleAttribute as String],
                            runtime: runtime, permittingRead: permittingRead)
                        if case .success(.some(let raw)) = roleRead[0], let leaf = raw as? String,
                           leafRoles.contains(leaf) {
                            observingRole(child, leaf)
                            guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                            if leaf == role || alsoMatching.contains(leaf) { hits.append(child) }
                            continue
                        }
                        let childrenRead = getNonHelpAttributes(child, [kAXChildrenAttribute as String],
                            runtime: runtime, permittingRead: permittingRead)
                        reads = [roleRead[0], childrenRead[0]]
                    } else {
                        reads = getNonHelpAttributes(child,
                            readsChildren ? [kAXRoleAttribute as String, kAXChildrenAttribute as String]
                                : [kAXRoleAttribute as String], runtime: runtime,
                            permittingRead: permittingRead)
                    }
                    let actualRole: String?
                    switch reads[0] {
                    case .success(let value): actualRole = value as? String
                    case .failure(let error) where !error.isDefinitiveAbsence:
                        observingRole(child, nil); return refuse(kAXRoleAttribute as String, error, knownRole: nil)
                    default: actualRole = nil
                    }
                    if requiresCompleteTraversal, actualRole == nil {
                        observingRole(child, nil)
                        return refuse(kAXRoleAttribute as String, .malformedAttribute, knownRole: nil)
                    }
                    observingRole(child, actualRole)
                    let descendants: [AXUIElement]
                    if readsChildren {
                        switch reads[1] {
                        case .success(let value):
                            if let value {
                                guard CFGetTypeID(value) == CFArrayGetTypeID() else {
                                    return refuse(kAXChildrenAttribute as String, .malformedChildren, knownRole: actualRole)
                                }
                                let array = unsafeDowncast(value, to: CFArray.self)
                                for index in 0..<CFArrayGetCount(array) {
                                    let item = unsafeBitCast(CFArrayGetValueAtIndex(array, index), to: CFTypeRef.self)
                                    guard CFGetTypeID(item) == AXUIElementGetTypeID() else {
                                        return refuse(kAXChildrenAttribute as String, .malformedChildren, knownRole: actualRole)
                                    }
                                }
                            }
                            descendants = value.map(decodeChildrenArray) ?? []
                        case .failure(let error) where error.isDefinitiveAbsence: descendants = []
                        // #1565, measured on Logic 13.0: a Browser row's AXButton answers AXChildren
                        // with -25200 in both the batched and the scalar read. The scalar Control Bar
                        // census already makes a freshly read terminal role a leaf; this is the same
                        // rule, so the two passes no longer disagree about one element.
                        case .failure where actualRole.map(terminalRoles.contains) == true: descendants = []
                        case .failure(let error):
                            return refuse(kAXChildrenAttribute as String, error, knownRole: actualRole)
                        }
                    } else { descendants = [] }
                    guard permittingRead() else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                    if actualRole == role || actualRole.map(alsoMatching.contains) == true { hits.append(child) }
                    if readsChildren { observingChildren(child, descendants) }
                    // A leaf role's subtree is not searched (see the caller for why that is safe).
                    if let actualRole, leafRoles.contains(actualRole) { continue }
                    if case .failure(let error) = visit(descendants, parent: child, remaining: remaining - 1) { return .failure(error) }
                }
                return .success(())
            }
            switch visit(rootChildren, parent: element, remaining: maxDepth) {
            case .success where walkStopped: return .failure(.init(raw: AXError.cannotComplete.rawValue))
            case .success: return .success(Census(element: hits.count == 1 ? hits[0] : nil,
                candidates: hits.count, matches: hits))
            case .failure(let error): return .failure(error)
            }
        }
        switch collectMatchingResult(
            of: element,
            role: role,
            title: title,
            identifier: identifier,
            maxDepth: maxDepth,
            runtime: runtime,
            requiresCompleteTraversal: requiresCompleteTraversal,
            leafRoles: leafRoles,
            permittingRead: permittingRead,
            observingRole: observingRole,
            observingChildren: observingChildren,
            visited: &visited,
            into: &hits
        ) {
        case .success:
            guard !walkStopped else { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
            return .success(Census(
                element: hits.count == 1 ? hits[0] : nil,
                candidates: hits.count,
                matches: hits
            ))
        case let .failure(error):
            return .failure(error)
        }
    }

    private static func collectMatching(
        of element: AXUIElement,
        role: String?,
        title: String?,
        identifier: String?,
        maxDepth: Int,
        runtime: Runtime,
        into results: inout [AXUIElement]
    ) {
        guard maxDepth > 0, !walkStopped else { return }
        for child in getChildren(element, runtime: runtime) {
            guard !walkStopped else { return }
            let roleMatch = role == nil || getRole(child, runtime: runtime) == role
            let titleMatch = title == nil || (!walkStopped && getTitle(child, runtime: runtime) == title)
            let idMatch = identifier == nil || (!walkStopped && getIdentifier(child, runtime: runtime) == identifier)
            if roleMatch && titleMatch && idMatch {
                results.append(child)
            }
            collectMatching(of: child, role: role, title: title, identifier: identifier,
                            maxDepth: maxDepth - 1, runtime: runtime, into: &results)
        }
    }

    private static func collectMatchingResult(
        of element: AXUIElement,
        role: String?,
        title: String?,
        identifier: String?,
        maxDepth: Int,
        runtime: Runtime,
        requiresCompleteTraversal: Bool,
        leafRoles: Set<String>,
        permittingRead: () -> Bool,
        observingRole: (AXUIElement, String?) -> Void,
        observingChildren: (AXUIElement, [AXUIElement]) -> Void,
        visited: inout ElementIdentitySet?,
        into results: inout [AXUIElement]
    ) -> Result<Void, AXStatusError> {
        guard maxDepth > 0 || requiresCompleteTraversal else { return .success(()) }
        guard permittingRead() else { return .failure(AXStatusError(raw: AXError.cannotComplete.rawValue)) }
        let children: [AXUIElement]
        switch childrenResult(element, runtime: runtime) {
        case let .success(observed):
            children = observed
            observingChildren(element, observed)
        case let .failure(error) where error.isDefinitiveAbsence:
            children = []
        case let .failure(error):
            return .failure(error)
        }
        // Opt-in proof readers cannot treat a depth-bound, unvisited subtree as empty.
        if maxDepth <= 0 {
            for child in children {
                guard permittingRead(), visited?.contains(child) == true else {
                    return .failure(AXStatusError(raw: AXError.cannotComplete.rawValue))
                }
            }
            return .success(())
        }
        for child in children {
            guard permittingRead() else { return .failure(AXStatusError(raw: AXError.cannotComplete.rawValue)) }
            if visited?.insert(child) == false { continue }
            var childRole: String?
            switch descendantMatchesResult(
                child,
                role: role,
                title: title,
                identifier: identifier,
                runtime: runtime,
                requiresCompleteTraversal: requiresCompleteTraversal,
                permittingRead: permittingRead,
                readRoleForPruning: !leafRoles.isEmpty,
                observingRole: { element, value in
                    childRole = value
                    observingRole(element, value)
                }
            ) {
            case .success(true):
                results.append(child)
            case .success(false):
                break
            case let .failure(error):
                return .failure(error)
            }
            if let childRole, leafRoles.contains(childRole) { continue }
            switch collectMatchingResult(
                of: child,
                role: role,
                title: title,
                identifier: identifier,
                maxDepth: maxDepth - 1,
                runtime: runtime,
                requiresCompleteTraversal: requiresCompleteTraversal,
                leafRoles: leafRoles,
                permittingRead: permittingRead,
                observingRole: observingRole,
                observingChildren: observingChildren,
                visited: &visited,
                into: &results
            ) {
            case .success:
                continue
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(())
    }

    private static func descendantMatchesResult(
        _ element: AXUIElement,
        role: String?,
        title: String?,
        identifier: String?,
        runtime: Runtime,
        requiresCompleteTraversal: Bool,
        permittingRead: () -> Bool,
        readRoleForPruning: Bool,
        observingRole: (AXUIElement, String?) -> Void
    ) -> Result<Bool, AXStatusError> {
        for (attribute, expected) in [
            (kAXRoleAttribute as String, role),
            (kAXTitleAttribute as String, title),
            (kAXIdentifierAttribute as String, identifier),
        ] {
            // An identifier-only census may still need the role before entering a subtree.
            guard expected != nil || (readRoleForPruning && attribute == kAXRoleAttribute as String) else { continue }
            guard permittingRead() else { return .failure(AXStatusError(raw: AXError.cannotComplete.rawValue)) }
            let value: String?
            switch stringAttributeResult(element, attribute, runtime: runtime) {
            case let .success(observed):
                value = observed
                if attribute == kAXRoleAttribute as String { observingRole(element, observed) }
            case let .failure(error):
                if attribute == kAXRoleAttribute as String { observingRole(element, nil) }
                return .failure(error)
            }
            if requiresCompleteTraversal && value == nil { return .failure(.malformedAttribute) }
            if let expected, value != expected { return .success(false) }
        }
        return .success(true)
    }

    private static func stringAttributeResult(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: Runtime
    ) -> Result<String?, AXStatusError> {
        let read: Result<String?, AXStatusError> = getAttributeResult(
            element,
            attribute,
            runtime: runtime
        )
        switch read {
        case let .success(value):
            return .success(value)
        case let .failure(error) where error.isDefinitiveAbsence:
            return .success(nil)
        case let .failure(error):
            return .failure(error)
        }
    }

    /// Everything in a file panel but the entries of its lists: a folder in view can hold thousands, and each costs
    /// several reads.
    static func findOutsideFileLists(in element: AXUIElement, maxDepth: Int, runtime: Runtime = .production) -> [AXUIElement] {
        guard maxDepth > 0, !walkStopped else { return [] }
        var found: [AXUIElement] = []
        for child in getChildren(element, runtime: runtime) {
            guard !walkStopped else { return [] }
            found.append(child)
            if let role = getRole(child, runtime: runtime), role == kAXListRole as String || contentTableRoles.contains(role) { continue }
            found += findOutsideFileLists(in: child, maxDepth: maxDepth - 1, runtime: runtime)
        }
        return walkStopped ? [] : found
    }

    /// Collect all descendants matching criteria. Useful for enumerating track headers, etc.
    static func findAllDescendants(
        of element: AXUIElement,
        role: String? = nil,
        maxDepth: Int = 5,
        outsideContentTables: Bool = false,
        runtime: Runtime = .production,
        batchingRoleAndChildren: Bool = false,
        notEntering skippedRole: String? = nil,
        observingRole: (AXUIElement, String?) -> Void = { _, _ in },
        observingChildren: (AXUIElement, [AXUIElement]) -> Void = { _, _ in }
    ) -> [AXUIElement] {
        var results: [AXUIElement] = []
        collectDescendants(of: element, role: role, notEntering: skippedRole, maxDepth: maxDepth, outsideContentTables: outsideContentTables, runtime: runtime,
            batchingRoleAndChildren: batchingRoleAndChildren,
            observingRole: observingRole, observingChildren: observingChildren, into: &results)
        return walkStopped ? [] : results
    }

    private static func collectDescendants(
        of element: AXUIElement,
        role: String?,
        notEntering skippedRole: String?,
        maxDepth: Int,
        outsideContentTables: Bool,
        runtime: Runtime,
        batchingRoleAndChildren: Bool,
        sampledChildren: [AXUIElement]? = nil,
        observingRole: (AXUIElement, String?) -> Void,
        observingChildren: (AXUIElement, [AXUIElement]) -> Void,
        into results: inout [AXUIElement]
    ) {
        guard maxDepth > 0, !walkStopped else { return }
        let children = sampledChildren ?? getChildren(element, runtime: runtime)
        observingChildren(element, children)
        for child in children {
            guard !walkStopped else { return }
            let matches: Bool
            var childChildren: [AXUIElement]?
            var observedRole: String?
            if let role {
                if batchingRoleAndChildren, !outsideContentTables, maxDepth > 1, runtime.attributeValuesResult != nil {
                    // One fresh node sample within this traversal, never another
                    // field's inventory. Last-depth nodes retain their role-only read.
                    let pair = getNonHelpAttributes(child, [kAXRoleAttribute, kAXChildrenAttribute] as [String], runtime: runtime)
                    if case .success(.some(let raw)) = pair[0] { observedRole = raw as? String }
                    else { observedRole = nil }
                    if case .success(.some(let raw)) = pair[1], CFGetTypeID(raw) == CFArrayGetTypeID() {
                        childChildren = decodeChildrenArray(raw)
                    } else { childChildren = [] }
                } else { observedRole = getRole(child, runtime: runtime) }
                observingRole(child, observedRole)
                if let skippedRole, observedRole == skippedRole { continue }
                matches = observedRole == role
            } else {
                if outsideContentTables { observedRole = getRole(child, runtime: runtime) }
                matches = true
            }
            if matches {
                results.append(child)
            }
            if outsideContentTables, let observedRole, contentTableRoles.contains(observedRole) { continue }
            collectDescendants(of: child, role: role, notEntering: skippedRole, maxDepth: maxDepth - 1, outsideContentTables: outsideContentTables, runtime: runtime,
                batchingRoleAndChildren: batchingRoleAndChildren, sampledChildren: childChildren,
                observingRole: observingRole, observingChildren: observingChildren, into: &results)
        }
    }

    /// Get the number of children without allocating the full array.
    static func getChildCount(_ element: AXUIElement, runtime: Runtime = .production) -> Int? {
        runtime.childCount(element)
    }

    /// Get the value of an element (kAXValueAttribute).
    static func getValue(_ element: AXUIElement, runtime: Runtime = .production) -> AnyObject? {
        runtime.attributeValue(element, kAXValueAttribute)
    }

    /// Get the description of an element (kAXDescriptionAttribute).
    static func getDescription(_ element: AXUIElement, runtime: Runtime = .production) -> String? {
        getAttribute(element, kAXDescriptionAttribute, runtime: runtime)
    }

    /// Get the help/tooltip text of an element (kAXHelpAttribute).
    static func getHelp(_ element: AXUIElement, runtime: Runtime = .production) -> String? {
        getAttribute(element, kAXHelpAttribute, runtime: runtime)
    }

    /// Get element screen position (kAXPositionAttribute) as CGPoint.
    /// H-6 (2026-05-08 enterprise review): pre-fix this used `as! AXValue`
    /// without a `CFGetTypeID` guard, so a malformed or mocked attribute
    /// could crash the process instead of returning nil. Now matches the
    /// guarded pattern already used by `LibraryAccessor`, `PluginInspector`,
    /// and `AXLogicProElements`.
    static func getPosition(_ element: AXUIElement, runtime: Runtime = .production) -> CGPoint? {
        guard let raw = runtime.attributeValue(element, kAXPositionAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast — guarded by CFGetTypeID above.
        let v = raw as! AXValue
        var pt = CGPoint.zero
        guard AXValueGetValue(v, .cgPoint, &pt) else { return nil }
        return pt
    }

    /// Get element screen size (kAXSizeAttribute) as CGSize.
    /// H-6: same `CFGetTypeID` guard as `getPosition`.
    static func getSize(_ element: AXUIElement, runtime: Runtime = .production) -> CGSize? {
        guard let raw = runtime.attributeValue(element, kAXSizeAttribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast — guarded by CFGetTypeID above.
        let v = raw as! AXValue
        var sz = CGSize.zero
        guard AXValueGetValue(v, .cgSize, &sz) else { return nil }
        return sz
    }

    /// H2 (P2-5) — decode a CGPoint from an already-fetched raw AX attribute
    /// value (e.g. from `AXUIElementCopyAttributeValue`). Verifies BOTH that it
    /// is an AXValue AND that the `.cgPoint` extraction succeeds, returning nil
    /// (fail-closed) on a non-AXValue or a wrong-subtype AXValue (e.g. a
    /// `.cgRect` AXValue). Originally hoisted the `AXValueGetValue` Bool check
    /// out of coordinate-click call sites that ignored it and would fall back
    /// to a (0,0) misclick on drift; those callers have since been removed by
    /// the coordinate-free campaign, and the remaining consumers use this for
    /// fail-closed position READS.
    static func point(fromRawAttribute raw: AnyObject?) -> CGPoint? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast — guarded by CFGetTypeID above.
        var pt = CGPoint.zero
        guard AXValueGetValue((raw as! AXValue), .cgPoint, &pt) else { return nil }
        return pt
    }

    /// H2 (P2-5) — CGSize counterpart of `point(fromRawAttribute:)`.
    static func size(fromRawAttribute raw: AnyObject?) -> CGSize? {
        guard let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast — guarded by CFGetTypeID above.
        var sz = CGSize.zero
        guard AXValueGetValue((raw as! AXValue), .cgSize, &sz) else { return nil }
        return sz
    }
}
