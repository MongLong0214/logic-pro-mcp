@preconcurrency import ApplicationServices
import Foundation
import os

/// One already-filtered, session-owned Key Commands window. The caller opens and
/// closes it. No dialog button (including Replace) is part of the write surface.
enum MIDIKeyCommandLearnSession {
    struct Proof: Equatable, Sendable {
        let entry: MIDIKeyCommandBindingCatalog.Entry
        fileprivate init(_ entry: MIDIKeyCommandBindingCatalog.Entry) { self.entry = entry }
    }

    typealias Entry = MIDIKeyCommandBindingCatalog.Entry
    typealias Result = MIDIKeyCommandSetup.LearnResult

    typealias Sender = @Sendable ([UInt8], @Sendable () -> Bool) async throws -> Void

    struct Runtime: Sendable {
        let ax: AXHelpers.Runtime
        // Re-census the owned window, foreground, filter and absence of sheets.
        let ownedWindow: @Sendable () -> AXUIElement?
        let locale: @Sendable () -> String?
        let permitsMutation: @Sendable () -> Bool
        var isCancelled: @Sendable () -> Bool = { Task.isCancelled }
        let send: Sender
        let settle: @Sendable () async -> Void
    }

    private struct Target: Sendable {
        let window: AXUIElement
        let row: AXUIElement
        let outline: AXUIElement
        let command: AXUIElement
        let assignment: AXUIElement
        let learn: AXUIElement

        /// Logic can rebuild the outline's row elements when Learn arms and deselects the row,
        /// so the row and its cells are re-identified by content on every read (resolve finds
        /// the one row whose command cell is this entry's name in the filtered list, with its
        /// control-surface cell in the same row). Window, outline and checkbox stay by identity.
        func matches(_ other: Self) -> Bool {
            CFEqual(window, other.window) && CFEqual(outline, other.outline) && CFEqual(learn, other.learn)
        }
    }

    private static func resolve(_ entry: Entry, _ runtime: Runtime, cleanup: Bool = false) -> Target? {
        let ax = runtime.ax
        guard let window = runtime.ownedWindow(), let locale = runtime.locale(),
              let query = MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: locale),
              case let outcome = MIDIKeyCommandAXSurface.read(
                in: window, entry: entry,
                labels: .init(commandNames: [query], controlSurfaceColumnTitles:
                    Set(AXLocalePolicy.keyCommandsControlSurfaceColumnTitle.labels)),
                runtime: ax
              ) else { return nil }
        guard case .resolved(let command, let assignment, _) = outcome else {
            Log.info("midi_learn_resolve surface=\(outcome)", subsystem: "keycmd")
            return nil
        }

        // Reconstruct ancestry from the same tree, so even a flat resolver's
        // geometric match cannot substitute a value from another outline row.
        typealias Node = (element: AXUIElement, outline: AXUIElement?, row: AXUIElement?)
        var queue: [Node] = [(window, nil, nil)]
        var name: Node?
        var value: Node?
        var button: AXUIElement?
        var cursor = 0
        while cursor < queue.count {
            guard queue.count <= 6_000, runtime.permitsMutation(),
                  cleanup || (!Task.isCancelled && !runtime.isCancelled()) else { return nil }
            var node = queue[cursor]
            cursor += 1
            let element = node.element
            guard let role = AXHelpers.getRole(element, runtime: ax) else { return nil }
            if role == (kAXSheetRole as String) { return nil }
            if role == (kAXOutlineRole as String) {
                node.outline = element
                node.row = nil
            } else if role == (kAXRowRole as String) {
                node.row = element
            } else if role == (kAXCheckBoxRole as String) {
                guard let title = AXHelpers.getTitle(element, runtime: ax) else { return nil }
                if AXLocalePolicy.learnNewAssignmentControl.labels.contains(title) {
                    guard button == nil else { return nil }
                    button = element
                }
            }
            if CFEqual(element, command) {
                guard name == nil else { return nil }
                name = node
            }
            if CFEqual(element, assignment) {
                guard value == nil else { return nil }
                value = node
            }
            switch AXHelpers.childrenResult(element, runtime: ax) {
            case .success(let children):
                queue.append(contentsOf: children.map { ($0, node.outline, node.row) })
            case .failure(let error) where error.isDefinitiveAbsence: break
            case .failure: return nil
            }
        }
        if name == nil || value == nil || button == nil {
            Log.info("midi_learn_resolve ancestry name=\(name != nil) value=\(value != nil) learn=\(button != nil)",
                     subsystem: "keycmd")
        }
        guard let row = name?.row, let outline = name?.outline, let learn = button,
              let otherRow = value?.row, let otherOutline = value?.outline,
              CFEqual(row, otherRow), CFEqual(outline, otherOutline),
              let current = runtime.ownedWindow(), CFEqual(window, current),
              runtime.locale() == locale else { return nil }
        return Target(window: window, row: row, outline: outline, command: command,
                      assignment: assignment, learn: learn)
    }

    private struct Reading {
        let selected: Bool
        let armed: Bool
        let enabled: Bool
        /// Another command row is selected. Logic deselects ours on arm (none selected is
        /// normal then), but a different selected row could take the learn.
        let foreignSelection: Bool
        let observation: MIDIKeyCommandBindingObservation
    }

    static func run(entry: Entry, runtime: Runtime) async -> Result {
        let ax = runtime.ax
        // Cancellation stops forward work. Custody is independently required
        // for every cleanup read and for the single inverse press.
        let lostSelection = OSAllocatedUnfairLock(initialState: false)
        @Sendable func held() -> Bool {
            runtime.permitsMutation() && !lostSelection.withLock { $0 }
        }
        @Sendable func authorized() -> Bool { !Task.isCancelled && !runtime.isCancelled() && held() }
        guard authorized(), MIDIKeyCommandBindingCatalog.learnable.contains(entry),
              MIDIKeyCommandsChannel.mappingTable[entry.operation] == entry.cc,
              (1...16).contains(entry.channel), entry.value == 127,
              let target = resolve(entry, runtime) else {
            return .failed(stage: "learn_target", cleanupConfirmed: true, writeAttempted: false)
        }

        @Sendable func read(allowInitialSelection: Bool = false, cleanup: Bool = false) -> Reading? {
            // Each refusal names its step in the log so a live run shows which field failed.
            func refuse(_ step: String) -> Reading? {
                Log.info("midi_learn_read refused step=\(step)", subsystem: "keycmd")
                return nil
            }
            guard held() else { return refuse("authorized") }
            guard let current = resolve(entry, runtime, cleanup: cleanup) else { return refuse("resolve") }
            guard target.matches(current) else {
                return refuse("identity window=\(CFEqual(target.window, current.window)) "
                    + "outline=\(CFEqual(target.outline, current.outline)) learn=\(CFEqual(target.learn, current.learn))")
            }
            guard AXHelpers.getRole(target.learn, runtime: ax) == (kAXCheckBoxRole as String),
                  let title = AXHelpers.getTitle(target.learn, runtime: ax),
                  AXLocalePolicy.learnNewAssignmentControl.labels.contains(title) else { return refuse("learn_title") }
            guard let enabled: Bool = AXHelpers.getAttribute(target.learn, kAXEnabledAttribute, runtime: ax) else {
                return refuse("learn_enabled")
            }
            guard let value = AXHelpers.getValue(target.learn, runtime: ax) as? NSNumber,
                  value == 0 || value == 1 else { return refuse("learn_value") }
            guard case .success(.elements(let selected)) = AXHelpers.getAXUIElementArrayRead(
                target.outline, kAXSelectedRowsAttribute, runtime: ax
            ) else { return refuse("selected_rows") }
            // Logic may clear selection while arming. A different row, even
            // briefly during send authorization, ends custody for this attempt.
            let selectedTarget = selected.count == 1 && CFEqual(selected[0], current.row)
            let foreign = !selected.isEmpty && !selectedTarget
            if !allowInitialSelection && foreign {
                lostSelection.withLock { $0 = true }
                return refuse("foreign_selection")
            }
            guard let raw = AXHelpers.getValue(current.assignment, runtime: ax) as? String else {
                return refuse("assignment_value")
            }
            guard held() else { return refuse("authorized_after") }
            if !CFEqual(target.row, current.row) {
                Log.info("midi_learn_read row element replaced; re-identified by content", subsystem: "keycmd")
            }
            Log.info("midi_learn_read value=\(value) enabled=\(enabled) selected=\(selected.count) raw=\(raw)",
                     subsystem: "keycmd")
            return Reading(
                selected: selectedTarget,
                armed: value == 1,
                enabled: enabled,
                foreignSelection: foreign,
                observation: MIDIKeyCommandBindingCatalog.observe(rawLabel: raw, expected: entry)
            )
        }

        // Never toggle an already armed control, including during cleanup. Disarm
        // only after this request observed the off-to-on transition on this row.
        // Logic applies a Learn press but can report the press as failed and publish AXValue
        // late (live 2026-12-19: the assignment record was written while the first read showed
        // off). Judge by the polled state, never by the press call's status. ≤2 s.
        func awaitArmed(_ wanted: Bool) async -> Reading? {
            var last: Reading?
            for _ in 0..<20 {
                guard held() else { return nil }
                if Task.isCancelled {
                    await Task { await runtime.settle() }.value
                } else {
                    await runtime.settle()
                }
                last = read(cleanup: true)
                if let last, last.armed == wanted { return last }
            }
            return last
        }

        func disarm() async -> Bool {
            guard let current = read(cleanup: true), !current.foreignSelection else { return false }
            if !current.armed { return true }
            guard current.enabled, held() else { return false }
            _ = AXHelpers.performAction(target.learn, kAXPressAction, runtime: ax)
            guard let final = await awaitArmed(false) else { return false }
            return !final.armed && !final.foreignSelection && held()
        }

        // Logic enables the Learn checkbox only once a key-command row is selected, so the first
        // read does not require it enabled; enabled is required after the selection below.
        guard let first = read(allowInitialSelection: true), !first.armed else {
            return .failed(stage: "learn_unavailable", cleanupConfirmed: false, writeAttempted: false)
        }
        func refusalBeforeArming(_ observation: MIDIKeyCommandBindingObservation) -> Result? {
            switch observation {
            case .missing, .otherSurfaceAssignment: return nil
            case .provisional, .unreadable:
                return .failed(stage: "learn_readback", cleanupConfirmed: true, writeAttempted: false)
            case .matchingLabelUnverifiedSource, .conflicting:
                return .conflict(cleanupConfirmed: true, writeAttempted: false)
            }
        }
        if let refusal = refusalBeforeArming(first.observation) { return refusal }
        // Assignments listed before Learn. Only our CC label is the landing.
        func listed(_ observation: MIDIKeyCommandBindingObservation) -> Int? {
            switch observation {
            case .missing: return 0
            case .otherSurfaceAssignment(_, let count): return count
            default: return nil
            }
        }
        guard let baseline = listed(first.observation) else {
            return .failed(stage: "learn_readback", cleanupConfirmed: true, writeAttempted: false)
        }
        @Sendable func landed(_ observation: MIDIKeyCommandBindingObservation) -> Bool {
            switch observation {
            case .matchingLabelUnverifiedSource: return true
            // A higher count is not ours: arming alone adds an empty assignment.
            default: return false
            }
        }
        if !first.selected {
            guard authorized(), AXHelpers.setAttribute(
                target.outline, kAXSelectedRowsAttribute, [target.row] as CFArray, runtime: ax
            ) else {
                return .failed(stage: "learn_select", cleanupConfirmed: true, writeAttempted: false)
            }
            await runtime.settle()
        }
        guard let selected = read(), selected.selected, !selected.armed,
              listed(selected.observation).map({ $0 == baseline }) ?? true else {
            return .failed(stage: "learn_selection", cleanupConfirmed: false, writeAttempted: false)
        }
        guard selected.enabled else {
            return .failed(stage: "learn_unavailable", cleanupConfirmed: false, writeAttempted: false)
        }
        if let refusal = refusalBeforeArming(selected.observation) { return refusal }
        guard authorized() else {
            return .failed(stage: "ownership_lost", cleanupConfirmed: true, writeAttempted: false)
        }
        _ = AXHelpers.performAction(target.learn, kAXPressAction, runtime: ax)
        // Live 2026-12-19: arming deselects the command row and adds an empty assignment (the
        // surface column turns into a bare count). Armed = this row's checkbox reading on.
        guard let armed = await awaitArmed(true), armed.armed, !armed.foreignSelection else {
            // Not seen armed within the window. If it armed late, disarm it; otherwise the
            // last read showing it off is the cleanup proof.
            let off: Bool
            if let now = read(cleanup: true), !now.armed { off = true } else { off = await disarm() }
            return .failed(stage: "learn_arm", cleanupConfirmed: off, writeAttempted: true)
        }
        // Logic can show its temporary "1" only after our observed off-to-on
        // transition. It is never an empty initial row or proof of a binding.
        switch armed.observation {
        case .missing, .provisional: break
        case .otherSurfaceAssignment:
            // Logic's temporary state while armed; a count already above baseline was not ours.
            guard !landed(armed.observation) else {
                return .failed(stage: "learn_readback", cleanupConfirmed: await disarm(), writeAttempted: true)
            }
        case .unreadable:
            return .failed(stage: "learn_readback", cleanupConfirmed: await disarm(), writeAttempted: true)
        case .matchingLabelUnverifiedSource, .conflicting:
            return .conflict(cleanupConfirmed: await disarm(), writeAttempted: true)
        }
        guard authorized() else {
            return .failed(stage: "ownership_lost", cleanupConfirmed: await disarm(), writeAttempted: true)
        }
        do {
            // Send only the binding value. A release while Learn is armed can
            // teach the wrong value. Never repeat an uncertain send.
            try await runtime.send([0xB0 | (entry.channel - 1), entry.cc, entry.value]) {
                guard authorized(), let live = read(), live.armed, !live.foreignSelection, authorized() else { return false }
                switch live.observation {
                case .missing, .provisional: return true
                case .otherSurfaceAssignment: return !landed(live.observation)
                default: return false
                }
            }
        } catch {
            let cleaned = await disarm()
            return .failed(stage: "learn_send", cleanupConfirmed: cleaned, writeAttempted: true)
        }

        for _ in 0..<10 {
            await runtime.settle()
            guard authorized() else {
                return .failed(stage: "ownership_lost", cleanupConfirmed: await disarm(), writeAttempted: true)
            }
            guard let current = read(), !current.foreignSelection else {
                let cleaned = !authorized() && held() ? await disarm() : false
                return .failed(stage: "learn_readback", cleanupConfirmed: cleaned, writeAttempted: true)
            }
            switch current.observation {
            case .missing, .provisional:
                continue
            case .otherSurfaceAssignment where !landed(current.observation):
                continue
            case .matchingLabelUnverifiedSource, .otherSurfaceAssignment:
                guard await disarm(), let final = read(cleanup: true), !final.armed,
                      landed(final.observation) else {
                    return .failed(stage: "learn_finalize", cleanupConfirmed: false, writeAttempted: true)
                }
                guard authorized() else {
                    return .failed(stage: "ownership_lost", cleanupConfirmed: true, writeAttempted: true)
                }
                return .learnedAndObserved(Proof(entry))
            case .conflicting:
                _ = await disarm()
                return .conflict(cleanupConfirmed: false, writeAttempted: true)
            case .unreadable:
                _ = await disarm()
                return .failed(stage: "learn_readback", cleanupConfirmed: false, writeAttempted: true)
            }
        }
        // Disarming cannot establish what happened to an unobserved assignment.
        _ = await disarm()
        return .failed(stage: "learn_timeout", cleanupConfirmed: false, writeAttempted: true)
    }
}
