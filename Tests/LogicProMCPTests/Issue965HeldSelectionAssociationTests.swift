@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

actor SendRemovalSagaResultBoundary: Channel {
    nonisolated let id: ChannelID = .accessibility
    let base: AccessibilityChannel
    let journal: SagaJournal
    let mode: String
    let operation: String
    let idempotencyKey: String
    let afterForward: @Sendable () -> Void
    let beforeForward: @Sendable () -> Void
    let observedOperation: @Sendable (String) -> Void
    let observedResult: @Sendable (ChannelResult) -> Void
    init(base: AccessibilityChannel, journal: SagaJournal, mode: String,
         operation: String = "mixer.set_send_output_verified", idempotencyKey: String = "owned-send-removal-saga",
         afterForward: @escaping @Sendable () -> Void = {},
         beforeForward: @escaping @Sendable () -> Void = {},
         observedOperation: @escaping @Sendable (String) -> Void = { _ in },
         observedResult: @escaping @Sendable (ChannelResult) -> Void = { _ in }) {
        self.base = base; self.journal = journal; self.mode = mode; self.afterForward = afterForward
        self.operation = operation; self.idempotencyKey = idempotencyKey
        self.beforeForward = beforeForward
        self.observedOperation = observedOperation
        self.observedResult = observedResult
    }
    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { await base.healthCheck() }
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        observedOperation(operation)
        if operation == self.operation { beforeForward() }
        if operation == self.operation, mode == "no_observer" {
            return .success(HonestContract.encodeStateA(extras: ["verified": true, "write_attempted": true]))
        }
        let result: ChannelResult
        if operation == self.operation, mode == "lost_observer" {
            if operation == "mixer.set_input_bus_verified" {
                result = await AccessibilityChannel.$inputChangeObserver.withValue(nil) {
                    await base.execute(operation: operation, params: params)
                }
            } else if operation == "mixer.set_send_level_verified" {
                result = await AccessibilityChannel.$sendLevelChangeObserver.withValue(nil) {
                    await base.execute(operation: operation, params: params)
                }
            } else if operation == "mixer.set_send_mode_verified" {
                result = await AccessibilityChannel.$sendModeChangeObserver.withValue(nil) {
                    await base.execute(operation: operation, params: params)
                }
            } else {
                result = await AccessibilityChannel.$sendCreationObserver.withValue(nil) {
                    await AccessibilityChannel.$sendChangeObserver.withValue(nil) {
                        await base.execute(operation: operation, params: params)
                    }
                }
            }
        } else { result = await base.execute(operation: operation, params: params) }
        if operation == self.operation { observedResult(result) }
        if operation == self.operation,
           sharedJSONObject(result.message)?["state"] as? String == "A" {
            afterForward()
            if mode == "cancel" { _ = await journal.cancel(idempotencyKey: idempotencyKey) }
            if mode == "failure" || mode.hasPrefix("late_inverse_") {
                return .error(HonestContract.encodeStateC(error: .readbackUnavailable, extras: ["write_attempted": true]))
            }
            if mode == "unverified" {
                return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: ["write_attempted": true]))
            }
        }
        return result
    }
}

/// A failure AFTER the real second writer's verified forward, not a response echo.
actor SelectedOutputSagaResultBoundary: Channel {
    nonisolated let id: ChannelID = .accessibility
    let base: AccessibilityChannel
    var failed = false
    let shouldFail: Bool
    let observed: @Sendable (ChannelResult) -> Void
    let observedName: @Sendable (ChannelResult) -> Void
    init(_ base: AccessibilityChannel, shouldFail: Bool = true,
         observed: @escaping @Sendable (ChannelResult) -> Void = { _ in },
         observedName: @escaping @Sendable (ChannelResult) -> Void = { _ in }) {
        self.base = base; self.shouldFail = shouldFail; self.observed = observed; self.observedName = observedName
    }
    func start() async throws {}
    func stop() async {}
    func healthCheck() async -> ChannelHealth { await base.healthCheck() }
    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        let result = await base.execute(operation: operation, params: params)
        if operation == "track.rename" { observedName(result) }
        if operation == "mixer.set_output_verified" { observed(result) }
        if shouldFail, operation == "mixer.set_output_verified", !failed,
           sharedJSONObject(result.message)?["state"] as? String == "A" {
            failed = true
            return .error(HonestContract.encodeStateC(error: .readbackUnavailable, extras: ["write_attempted": true]))
        }
        return result
    }
}

@Suite("#965 held selection association", .serialized)
struct Issue965HeldSelectionAssociationTests {
    @Test func heldWindowMembershipRejectsNonAXMembers() throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = true
        defer { f.removeBundle() }
        let applicationAttributes = [kAXFrontmostAttribute, kAXWindowsAttribute,
            kAXMainWindowAttribute, kAXFocusedWindowAttribute] as [String]
        f.routingReadResult = { element, attribute in
            guard f.routingLateScopeInjected, CFEqual(element, f.app), attribute == kAXWindowsAttribute as String,
                  f.activeBulkAttributes == applicationAttributes else { return nil }
            return .success(NSArray(array: [f.window as AnyObject, NSNumber(value: 7)]))
        }
        let claim = try #require(gate.tryAcquire(operation: "typed-held-window-census"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            #expect(held.permitsRead())
            f.routingLateScopeInjected = true
            #expect(!held.permitsRead(), "Known main/focused handles do not make a malformed window census complete")
            f.routingLateScopeInjected = false
            #expect(!held.permitsRead(), "A later valid window census cannot revive lost custody")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test(arguments: ["bar", "window", "record_branch"], [false, true])
    func transportParentCensusRejectsNonAXMembers(parent: String, bulk: Bool) throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = true
        defer { f.removeBundle() }
        let bar = f.builder.element(1_965_720), record = f.builder.element(1_965_722)
        let wrapper = f.builder.element(1_971_904)
        if parent == "record_branch" {
            f.builder.setRole(wrapper, kAXGroupRole as String)
            f.builder.setChildren(wrapper, [record])
            f.builder.setChildren(bar, [f.builder.element(1_965_721), wrapper])
        }
        let corruptedParent = parent == "window" ? f.window : parent == "bar" ? bar : wrapper
        let claim = try #require(gate.tryAcquire(operation: "typed-transport-parent-census"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let base = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: base, expectedProject: nil, requiresProjectReference: false))
            let rawChildren: @Sendable () -> AnyObject = {
                NSArray(array: f.builder.makeAXRuntime().children(corruptedParent).map { $0 as AnyObject }
                    + [NSNumber(value: 7)])
            }
            let bulkRead = try #require(base.ax.attributeValuesResult)
            let mixedBulkRead: @Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError> = { element, attributes in
                let reading = bulkRead(element, attributes)
                guard f.routingLateScopeInjected, CFEqual(element, corruptedParent),
                      let index = attributes.firstIndex(of: kAXChildrenAttribute as String) else { return reading }
                return reading.map { original in
                    var changed = original; changed[index] = rawChildren(); return changed
                }
            }
            let ax = AXHelpers.Runtime(axApp: base.ax.axApp, attributeValue: base.ax.attributeValue,
                attributeIsSettable: base.ax.attributeIsSettable, setAttributeValue: base.ax.setAttributeValue,
                children: base.ax.children, performAction: base.ax.performAction, childCount: base.ax.childCount,
                actionNames: base.ax.actionNames, childrenResult: { element in
                    if f.routingLateScopeInjected, CFEqual(element, corruptedParent) {
                        return AXHelpers.projectChildrenStatus(.success, rawChildren())
                    }
                    return AXHelpers.childrenResult(element, runtime: base.ax)
                }, attributeValueResult: base.ax.attributeValueResult,
                attributeValuesResult: bulk ? mixedBulkRead : nil)
            let runtime = AXLogicProElements.Runtime(logicProPID: base.logicProPID, ax: ax,
                executeAppleScript: base.executeAppleScript, onScreenWindowList: base.onScreenWindowList,
                postPopupMenuEscape: base.postPopupMenuEscape, focusedApplicationPID: base.focusedApplicationPID)
            #expect(AccessibilityChannel.HeldSelectionAssociation.stoppedTransportPathsMatch(
                held.transportPaths, activity: held.transport, window: f.window, logic: runtime))
            f.routingLateScopeInjected = true
            #expect(!AccessibilityChannel.HeldSelectionAssociation.stoppedTransportPathsMatch(
                held.transportPaths, activity: held.transport, window: f.window, logic: runtime),
                "Expected native children plus a non-AX member is an unreadable census in either path")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aSharedTransportAncestorIsReadAfterItsSeparateChildBranch(bulk: Bool) throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = bulk
        defer { f.removeBundle() }
        let bar = f.builder.element(1_965_720), play = f.builder.element(1_965_721)
        let record = f.builder.element(1_965_722), wrapper = f.builder.element(1_971_903)
        f.builder.setRole(wrapper, kAXGroupRole as String)
        f.builder.setChildren(wrapper, [record])
        f.builder.setChildren(bar, [play, wrapper])
        let claim = try #require(gate.tryAcquire(operation: "branched-native-transport"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            #expect(held.permitsRead())
            #expect(held.transportPaths[1].contains(where: { CFEqual($0, wrapper) }))
            f.routingLateScopeInjected = false
            f.routingRead = { element, attribute in
                guard !f.routingLateScopeInjected, CFEqual(element, wrapper), attribute == kAXParentAttribute as String else { return }
                f.routingLateScopeInjected = true
                f.builder.setChildren(bar, [play])
            }
            #expect(!held.permitsRead(), "A later branch's native read must not reuse an earlier shared-parent census")
            #expect(f.routingLateScopeInjected)
            f.routingRead = nil
            f.builder.setChildren(bar, [play, wrapper])
            #expect(!held.permitsRead(), "Restored branches cannot revive refused transport custody")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aTransportDecisionReadsEachSharedAncestorOnce(deep: Bool) throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = true
        defer { f.removeBundle() }
        let bar = f.builder.element(1_965_720)
        if deep {
            let wrapper = f.builder.element(1_971_901)
            f.builder.setRole(wrapper, kAXGroupRole as String)
            f.builder.setChildren(wrapper, [bar])
            f.builder.setChildren(f.window, [f.rail, f.mixer, wrapper])
        }
        let claim = try #require(gate.tryAcquire(operation: "shared-native-transport"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            #expect(held.permitsRead())
            var ancestors: [AXUIElement] = []
            for path in held.transportPaths {
                for parent in path.dropFirst().dropLast() where !ancestors.contains(where: { CFEqual($0, parent) }) {
                    ancestors.append(parent)
                }
            }
            #expect(!ancestors.isEmpty)
            f.reciprocalPathBatchCalls = 0
            #expect(AccessibilityChannel.HeldSelectionAssociation.stoppedTransportPathsMatch(
                held.transportPaths, activity: held.transport, window: f.window, logic: runtime))
            #expect(f.reciprocalPathBatchCalls == ancestors.count,
                "Each actual common ancestor needs one fresh reciprocal census within this decision")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test(arguments: ["play_value", "play_parent", "record_parent", "bar_parent", "bar_children"], [false, true])
    func aRecordReadCannotPreserveEarlierTransportCustody(fault: String, bulk: Bool) throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = bulk
        defer { f.removeBundle() }
        let claim = try #require(gate.tryAcquire(operation: "late-native-transport"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            #expect(held.permitsRead())
            let bar = held.transport.controlBar, play = held.transport.play, record = held.transport.record
            let foreign = f.builder.element(1_971_902)
            f.routingLateScopeInjected = false
            f.routingRead = { element, attribute in
                guard !f.routingLateScopeInjected, CFEqual(element, record), attribute == kAXValueAttribute as String else { return }
                f.routingLateScopeInjected = true
                switch fault {
                case "play_value": f.builder.setAttribute(play, kAXValueAttribute as String, NSNumber(value: 1))
                case "play_parent": f.builder.setAttribute(play, kAXParentAttribute as String, foreign)
                case "record_parent": f.builder.setAttribute(record, kAXParentAttribute as String, foreign)
                case "bar_parent": f.builder.setAttribute(bar, kAXParentAttribute as String, foreign)
                case "bar_children": f.builder.setChildren(bar, [record])
                default: Issue.record("Unknown transport fault")
                }
            }
            #expect(!held.permitsRead(), "The real held read must refuse transport custody lost during Record")
            #expect(f.routingLateScopeInjected, "Reach the deciding native Record value")
            f.routingRead = nil
            f.builder.setAttribute(play, kAXValueAttribute as String, NSNumber(value: 0))
            f.builder.setChildren(bar, [play, record])
            f.builder.setAttribute(bar, kAXParentAttribute as String, f.window)
            #expect(!held.permitsRead(), "Restoring controls cannot revive the refused held observation")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test("One coupled-editor decision reuses its already-held stopped transport",
        arguments: ["held", "fallback", "play", "record", "bad_play", "bad_record", "play_role", "record_role",
                    "replaced_bar", "replaced_record", "competing_bar", "late_competing_bar",
                    "late_focus", "late_document", "late_source", "late_header", "late_header_role", "late_rail_role", "late_mixer", "late_peer",
                    "cancel", "lost", "fresh_values"])
    func coupledEditorGuardDoesNotRediscoverItsHeldTransport(_ fault: String) async throws {
        let f = try Fixture(), gate = LogicMutationGate()
        f.useBulkReads = true
        defer { f.removeBundle() }
        let claim = try #require(gate.tryAcquire(operation: "coupled-editor-transport"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
            cancellationRequested: { fault == "cancel" && f.routingLateScopeInjected })
        try OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            #expect(held.permitsRead())
            let pair = AccessibilityChannel.HeldSelectionAssociation.Pair(
                track: .init(window: f.window, header: f.headers[0], document: f.bundle.absoluteString, runtime: runtime),
                strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[1], document: f.bundle.absoluteString))
            let editor = f.builder.element(1_971_801)
            f.builder.setRole(editor, kAXTextFieldRole as String)
            f.builder.setAttribute(editor, kAXValueAttribute as String, "Duplicate")
            f.builder.setAttributeSettable(editor, kAXValueAttribute as String, true)
            f.builder.setAttribute(editor, kAXWindowAttribute as String, f.window)
            f.builder.setChildren(editor, [])
            f.builder.setChildren(f.headers[0], [editor])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
            let play = f.builder.element(1_965_721), record = f.builder.element(1_965_722)
            let otherBar = f.builder.element(1_971_802), otherRecord = f.builder.element(1_971_803)
            f.builder.setRole(otherBar, kAXGroupRole as String)
            f.builder.setAttribute(otherBar, kAXDescriptionAttribute as String, "Control Bar")
            f.builder.setRole(otherRecord, kAXCheckBoxRole as String)
            f.builder.setAttribute(otherRecord, kAXTitleAttribute as String, "Record")
            f.builder.setAttribute(otherRecord, kAXValueAttribute as String, NSNumber(value: 0))
            if fault == "play" { f.builder.setAttribute(play, kAXValueAttribute as String, NSNumber(value: 1)) }
            if fault == "bad_play" { f.builder.setAttribute(play, kAXValueAttribute as String, "unknown") }
            if fault == "bad_record" { f.builder.setAttribute(record, kAXValueAttribute as String, NSNumber(value: 0.5)) }
            if fault == "play_role" { f.builder.setRole(play, kAXTextFieldRole as String) }
            if fault == "record_role" { f.builder.setRole(record, kAXTextFieldRole as String) }
            if fault == "competing_bar" {
                f.builder.setChildren(otherBar, [otherRecord])
                f.builder.setChildren(f.window, [f.rail, f.mixer, f.builder.element(1_965_720), otherBar])
            }
            if fault == "lost" { #expect(!held.permitsRead()) }
            f.routingRead = { element, attribute in
                if f.coupledGuardCountDiscovery || f.coupledGuardRecordReads == 0,
                   CFEqual(element, f.builder.element(1_965_720)),
                   attribute == kAXDescriptionAttribute as String { f.coupledGuardBarReads += 1 }
                if attribute == kAXValueAttribute as String {
                    if CFEqual(element, play) {
                        f.coupledGuardPlayReads += 1
                        if fault == "record" { f.builder.setAttribute(record, kAXValueAttribute as String, NSNumber(value: 1)) }
                        if fault == "replaced_record" { f.builder.setChildren(f.builder.element(1_965_720), [play, otherRecord]) }
                        if fault == "replaced_bar" || fault == "late_competing_bar" {
                            f.builder.setChildren(otherBar, [otherRecord])
                            f.builder.setChildren(f.window, fault == "replaced_bar" ? [f.rail, f.mixer, otherBar]
                                : [f.rail, f.mixer, f.builder.element(1_965_720), otherBar])
                        }
                    }
                    if CFEqual(element, record) {
                        f.coupledGuardRecordReads += 1
                        if fault == "late_focus" { f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, otherRecord) }
                        if fault == "late_document" { f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/foreign.logicx") }
                        if fault == "late_source" { f.builder.setChildren(f.mixer, [f.strips[0]]) }
                        if fault == "late_header" { f.builder.setChildren(f.rail, [f.headers[1]]) }
                        if fault == "late_header_role" { f.builder.setRole(f.headers[0], kAXTextFieldRole as String) }
                        if fault == "late_rail_role" { f.builder.setRole(f.rail, kAXTextFieldRole as String) }
                        if fault == "late_mixer" { f.builder.setChildren(f.window, [f.rail, f.builder.element(1_965_720)]) }
                        if fault == "late_peer" { f.builder.setChildren(f.mixer, [otherRecord, f.strips[1]]) }
                        if fault == "cancel" { f.routingLateScopeInjected = true }
                    }
                }
            }
            let bar = AXLogicProElements.getControlBar(in: f.window, runtime: runtime.ax)
            if fault != "competing_bar" {
                let currentBar = try #require(bar)
                #expect(CFEqual(currentBar, held.transport.controlBar))
            }
            let oneDiscoveryReads = f.coupledGuardBarReads
            #expect(oneDiscoveryReads > 0)
            f.coupledGuardBarReads = 0
            f.coupledGuardPopulationScans = 0
            let admitted = ExactTrackNameAdapter.permitsCoupledEditorRead(editor, pair: pair, names: ["Duplicate"],
                transportProof: fault == "fallback" ? nil : held)
            if ["held", "fallback", "fresh_values"].contains(fault) {
                #expect(admitted)
                #expect(f.coupledGuardPlayReads > 0 && f.coupledGuardRecordReads > 0,
                    "Reach both actual deciding values, not an earlier refusal")
                if fault != "fallback" {
                    #expect(f.coupledGuardPopulationScans == 0,
                        "Renew the original complete owned paths/census instead of globally rediscovering a held Mixer")
                    #expect(f.coupledGuardBarReads <= oneDiscoveryReads,
                        "Do not repeat whole Control Bar discovery before deciding Record")
                } else { #expect(f.coupledGuardPopulationScans > 0) }
                if fault == "held" {
                    // The original rail's strict rows are already held. Its
                    // renewal must not rediscover unrelated Control Bar data;
                    // keep the one actual transport uniqueness discovery.
                    f.coupledGuardBarReads = 0
                    f.coupledGuardCountDiscovery = true
                    let playReads = f.coupledGuardPlayReads, recordReads = f.coupledGuardRecordReads
                    #expect(held.permitsCoupledEditorTransportRead(pair: pair))
                    #expect(f.coupledGuardBarReads == oneDiscoveryReads)
                    #expect(f.coupledGuardPopulationScans == 0)
                    #expect(f.coupledGuardPlayReads > playReads && f.coupledGuardRecordReads > recordReads)
                    f.coupledGuardCountDiscovery = false
                }
                if fault == "fresh_values" {
                    let reads = f.coupledGuardRecordReads
                    f.builder.setAttribute(record, kAXValueAttribute as String, NSNumber(value: 1))
                    #expect(!ExactTrackNameAdapter.permitsCoupledEditorRead(editor, pair: pair, names: ["Duplicate"], transportProof: held))
                    #expect(f.coupledGuardRecordReads > reads)
                }
            } else {
                #expect(!admitted)
                if fault.hasPrefix("late_") || ["record", "replaced_bar", "replaced_record", "cancel"].contains(fault) {
                    #expect(f.coupledGuardPlayReads > 0)
                }
            }
        }
        #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
    }

    @Test("A held input popup may move focus without losing its original complete association",
          arguments: ["unchanged", "unchanged_focus", "popup_no_focused_window", "popup_unchanged_no_focused_window", "ordinary_no_focused_window", "popup_unreadable_window", "popup_foreign_window", "foreign_document", "foreign_focus", "detached_search", "retired_strip", "changed_selection", "playing", "rail", "rail_unchanged", "rail_missing_relationship", "rail_changed_child", "rail_editor", "rail_final_child_drift", "rail_final_focus_drift", "rail_final_rail_editor", "rail_final_rail_insertion"])
    func ownedPopupFocusPreservesOnlyActualHeldCustody(_ fault: String) async throws {
        let f = try Fixture(), gate = LogicMutationGate()
        defer { f.removeBundle() }
        if fault.hasPrefix("rail") {
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        }
        _ = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
            commandParams: ["domains": .array([.string("associations")])], mutationGate: gate) {
            let base = f.builder.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, attribute in
                if ["rail_final_child_drift", "rail_final_focus_drift", "rail_final_rail_editor", "rail_final_rail_insertion"].contains(fault), f.ownedPopupObservationStarted,
                   CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                    f.passivePermissionFocusReads += 1
                    if f.passivePermissionFocusReads == 2 {
                        if fault == "rail_final_child_drift" {
                            f.routingLateScopeInjected = true
                            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
                        } else { f.passivePermissionArmed = true }
                    }
                }
                if fault == "rail_final_focus_drift", f.passivePermissionArmed,
                   CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    let foreign = f.builder.element(1_965_983)
                    f.builder.setRole(foreign, kAXTextFieldRole as String)
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                    f.routingLateScopeInjected = true
                }
                if ["rail_final_rail_editor", "rail_final_rail_insertion"].contains(fault), f.passivePermissionArmed,
                   CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    if fault == "rail_final_rail_editor" { f.builder.setRole(f.rail, kAXTextFieldRole as String) }
                    f.routingLateScopeInjected = true
                }
                return nil
            }, attributeValueResultHandler: { element, attribute in
                if fault.hasPrefix("rail"), CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                    kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                    if fault == "rail_final_rail_insertion", f.routingLateScopeInjected,
                       attribute == kAXInsertionPointLineNumberAttribute as String { return .success(NSNumber(value: 1)) }
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                if fault == "rail_missing_relationship", f.ownedPopupObservationStarted,
                   CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                if f.ownedPopupObservationStarted, CFEqual(element, f.app), attribute == kAXFocusedWindowAttribute as String {
                    if ["popup_no_focused_window", "popup_unchanged_no_focused_window", "ordinary_no_focused_window"].contains(fault) {
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    if fault == "popup_unreadable_window" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                }
                if f.strips.contains(where: { CFEqual($0, element) }),
                   attribute == kAXValueAttribute as String || attribute == kAXSelectedTextAttribute as String {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
            let logic = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: base.ax,
                executeAppleScript: { _ in Issue.record("No scripts"); return .error("forbidden") },
                onScreenWindowList: { [] }, focusedApplicationPID: { 4242 })
            guard let association = AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: logic, expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: fault.hasPrefix("rail")) else {
                Issue.record("Fixture must hold a real association before its popup"); return .init(content: [])
            }
            let root = f.builder.element(1_965_980), search = f.builder.element(1_965_981)
            f.builder.setRole(root, kAXMenuRole as String)
            f.builder.setRole(search, kAXTextFieldRole as String)
            f.builder.setChildren(search, []); f.builder.setChildren(root, [search])
            f.builder.setChildren(f.mixer, f.strips + [root])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, search)
            f.ownedPopupObservationStarted = true
            switch fault {
            case "rail_unchanged", "rail_final_rail_editor", "rail_final_rail_insertion":
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, association.originalFocus)
            case "unchanged_focus", "popup_unchanged_no_focused_window", "ordinary_no_focused_window":
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, association.originalFocus)
                f.builder.setAttribute(association.originalFocus, kAXInsertionPointLineNumberAttribute as String, 0)
                // Owner decision 2026-11-16: this native-shaped strip (insertion point, nothing settable)
                // is no longer text editing, but it is not ordinary focus: the full passive-strip witness
                // still has to qualify it.
                #expect(AccessibilityChannel.readLogicKeyboardFocus(runtime: logic) == .passiveInsertionPoint(role: kAXLayoutItemRole as String),
                    "The existing full passive-strip witness, not a global focus exemption, must qualify this native-shaped control")
            case "foreign_document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            case "popup_foreign_window": f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, f.builder.element(1_965_982))
            case "foreign_focus": f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.headers[0])
            case "detached_search": f.builder.setChildren(root, [])
            case "retired_strip": f.builder.setChildren(f.mixer, [f.strips[1], root])
            case "changed_selection":
                f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            case "playing": f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
            case "rail_changed_child": f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            case "rail_editor": f.builder.setRole(f.rail, kAXTextFieldRole as String)
            default: break
            }
            let permitted = fault == "ordinary_no_focused_window" ? association.permitsRead() : association.permitsOwnedPopupRead(root)
            if ["unchanged", "unchanged_focus", "popup_no_focused_window", "popup_unchanged_no_focused_window", "rail", "rail_unchanged"].contains(fault) { #expect(permitted) } else { #expect(!permitted) }
            #expect(f.builder.actionCalls.isEmpty)
            if fault == "rail_final_child_drift" {
                #expect(f.routingLateScopeInjected, "Reach the deciding popup-focus read before refusing the changed original child")
            }
            if fault == "rail_final_focus_drift" {
                #expect(f.routingLateScopeInjected, "Move focus during the final child read without changing the original child or header")
            }
            if ["rail_final_rail_editor", "rail_final_rail_insertion"].contains(fault) {
                #expect(f.routingLateScopeInjected, "Change passive rail metadata during the final child read while retaining its CF focus identity")
            }
            return .init(content: [])
        }
    }
    @Test func publicDescriptionDistinguishesPhysicalPairsFromWholePopulation() {
        let description = ProjectDispatcher.tool.description ?? ""
        #expect(description.contains("held exclusive selection"), "Describe the implemented physical observation, not name/index joins")
        #expect(description.contains("partial association pairs"), "A bounded pair witness is not complete population coverage")
        #expect(!description.contains("actual track-to-strip associations remain unimplemented"), "The registered producer already publishes verified physical pairs")
        #expect(description.contains("complete population remain unqualified"), "Do not turn a capability-description correction into a native/global acceptance claim")
    }

    @Test(arguments: ["unchanged", "editor", "foreign_document", "foreign_window", "retired_focus", "playing", "changed_selection", "deciding_focus_window", "deciding_focus_document", "transport_on_strip_census"])
    func passiveHelpPermissionDoesNotReacquireAssociationAuthority(condition: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        let gate = LogicMutationGate()
        _ = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
            commandParams: ["domains": .array([.string("associations")])], mutationGate: gate) {
            let base = f.builder.makeLogicRuntime(appElement: f.app, attributeValueHandler: { element, attribute in
                if f.headers.contains(where: { CFEqual($0, element) }), attribute == kAXSelectedAttribute as String {
                    f.passivePermissionSelectionReads += 1
                }
                if f.passivePermissionArmed, CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                    f.passivePermissionFocusReads += 1
                    if f.passivePermissionFocusReads == 2 {
                        if condition == "deciding_focus_window" {
                            let foreign = f.builder.element(1_965_799)
                            f.builder.setAttribute(f.app, kAXMainWindowAttribute as String, foreign)
                            f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, foreign)
                        } else if condition == "deciding_focus_document" {
                            f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                    }
                }
                if f.passivePermissionArmed, condition == "transport_on_strip_census",
                   CFEqual(element, f.strips[0]), attribute == kAXRoleAttribute as String {
                    f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
                }
                return nil
            }, attributeValueResultHandler: { element, attribute in
                if f.strips.contains(where: { CFEqual($0, element) }),
                   attribute == kAXValueAttribute as String || attribute == kAXSelectedTextAttribute as String {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
            let logic = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: base.ax,
                executeAppleScript: { _ in Issue.record("No scripts"); return .error("forbidden") },
                onScreenWindowList: { [] }, focusedApplicationPID: { 4242 })
            guard let association = AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: logic, expectedProject: nil, requiresProjectReference: false) else {
                Issue.record("Expected a qualified original association")
                return .init(content: [])
            }
            let scope = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
            scope.retainAssociation(association)
            f.passivePermissionSelectionReads = 0
            f.passivePermissionArmed = true
            switch condition {
            case "editor": f.builder.setAttribute(f.strips[1], kAXNumberOfCharactersAttribute as String, 1)
            case "foreign_document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            case "foreign_window": f.builder.setAttribute(f.app, kAXFocusedWindowAttribute as String, f.builder.element(1_965_799))
            case "retired_focus": f.builder.setChildren(f.mixer, [f.strips[0]])
            case "playing": f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
            case "changed_selection":
                f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            default: break
            }
            let permitted = scope.permits()
            if condition == "unchanged" || condition == "changed_selection" || condition == "transport_on_strip_census" {
                #expect(permitted)
            } else {
                #expect(!permitted)
            }
            #expect(f.passivePermissionSelectionReads == 0, "Passive Help permission must not scan selection twice; action and publication boundaries retain the full association proof")
            #expect(f.selections.isEmpty && f.scrollWrites.isEmpty)
            if condition == "changed_selection" {
                #expect(!association.permitsRead(), "The read-only focus witness cannot authorize association actions")
            } else if condition == "transport_on_strip_census" {
                #expect(!association.permitsRead(), "Full association census must precede its deciding stopped-transport checks")
            }
            return .init(content: [])
        }
    }

    @Test("Passive Help retains a fresh final focus/window tuple and separate document bookend",
          arguments: ["unchanged", "legacy", "null_fallback", "failure", "short", "focus_type", "main_type", "window_type",
                      "foreign_focus", "foreign_main", "foreign_window", "absent", "late_document"])
    func passiveHelpFinalAppTupleIsFreshAndStrict(fault: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        f.useBulkReads = fault != "legacy"
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            f.passiveFinalAppTupleFault = fault
            #expect(association.permitsPassiveFocusRead() == ["unchanged", "legacy", "null_fallback"].contains(fault))
            #expect(f.passiveFinalAppTupleReads == (fault == "legacy" ? 0 : 1),
                    "Read the original app's final focus and both windows together, not an earlier ownership tuple")
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    final class Fixture: @unchecked Sendable {
        let builder = FakeAXRuntimeBuilder()
        let app: AXUIElement
        let window: AXUIElement
        let rail: AXUIElement
        let mixer: AXUIElement
        let headers: [AXUIElement]
        let strips: [AXUIElement]
        let scroll: AXUIElement
        private var scratch: TestScratch?
        let bundle: URL
        var selections: [Int] = []
        var focusRestorationWrites: [AXUIElement] = []
        var globalFocusClassificationsDuringHeldEntry = 0
        var guardedEntryHelpReads = 0
        var focusOrderFaultInjected = false
        var helpReadsAfterFocusOrderFault = 0
        var cleanupTransportReads = 0
        var cleanupTransportReadsAtWrite = 0
        var cleanupScopeInjected = false
        var focusRestorationAckOnly = false
        var selectedFocusAckOnly = false
        var wholeHeaderSelectionReads = 0
        var ownedPopupObservationStarted = false
        var scrollWrites: [Double] = []
        var viewportReadsAfterSelection = 0
        var selectedRelationshipReads = 0
        var inverseValueReadCount = 0
        var viewportFaultAtRead: Int?
        var viewportFaultInjected = false
        var transientViewportReplacementRestored = false
        var transientViewportEntryObserved = false
        var transientViewportEntryArmed = false
        var transientViewportEntryInjected = false
        var postInverseViewportReads = 0
        var postInverseViewportFailureInjected = false
        var referenceCurrent = true
        var useBulkReads = false
        var batchReadCalls = 0
        var reciprocalPathBatchCalls = 0
        var pathBatchFault: String?
        var windowScopeBatchCalls = 0
        var windowScopeBatchFault: String?
        var windowCustodyBatchCalls = 0
        var windowCustodySingleReads = 0
        var windowCustodyFault: String?
        var passiveFinalAppTupleReads = 0
        var passiveFinalAppTupleFault: String?
        var activeBulkAttributes: [String]?
        var fault: String?
        var transientEditorRead = false
        var transientForeignRead = false
        var delayedOwnFocusRead = false
        var delayedOwnFocusDuration: Duration?
        var delayedOwnFocusUntil: ContinuousClock.Instant?
        var transientViewportValueFailures = 0
        var metadataReads = 0
        var focusReadsBeforeWrite = [0, 0]
        var scopeLossPhase: Int?
        var scopeLossRead: Int?
        var scopeLossInjected = false
        var loseNextSelectionRead = false
        var postRestoreSelectionFaults = 0
        var volatileSlider: AXUIElement?
        var transientZoomRoleObserved = false
        var zoomRoleReadsAfterSelection = 0
        var zoomRoleReadsAtFirstValue: Int?
        var zoomRoleFaultAtRead: Int?
        // Association-only cases intentionally have focus but no selected child.
        // Control writers need the actual selection: header zero owns strip one.
        private var publishesMixerSelection = false
        func enableControlSelection() {
            publishesMixerSelection = true
            builder.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [routingReplacement ?? strips[1]])
        }

        // Logic redraws a selected strip with a new AX handle. Only transfer an
        // existing singleton, leaving deliberately missing or divergent reads alone.
        private func redrawSelection(from old: AXUIElement, to new: AXUIElement) {
            let key = kAXSelectedChildrenAttribute as String
            guard let children = builder.attributeValue(mixer, key) as? [AXUIElement],
                  children.count == 1, CFEqual(children[0], old) else { return }
            builder.setAttribute(mixer, key, [new])
        }
        var routingReplacement: AXUIElement? {
            didSet { redrawSelection(from: oldValue ?? strips[1], to: routingReplacement ?? strips[1]) }
        }
        var inputReadReplacementPeer: AXUIElement?
        var routingOtherReplacement: AXUIElement? {
            didSet { redrawSelection(from: oldValue ?? strips[0], to: routingOtherReplacement ?? strips[0]) }
        }
        var routingDelayedReceiverRedrawArmed = false
        var routingDelayedReceiverRenewalTriggered = false
        var routingDelayedReceiverCensusReads = 0
        var routingDelayedReceiverRedrawInjected = false
        var routingDelayedReceiverFocusFault: String?
        var routingDelayedReceiverActionBoundaryFault: String?
        var routingDelayedReceiverActionBoundaryInjected = false
        var routingDelayedReceiverFocusReads = 0
        var routingDelayedReceiverGeometryFault: String?
        var routingDelayedReceiverGeometryInjected = false
        var routingDelayedReceiverRecoveryFault: String?
        var routingDelayedReceiverRecoveryInjected = false
        var routingDelayedReceiverInputFailures = 0
        var routingDelayedReceiverCurrentIndexFailures = 0
        var routingDelayedMixerOwner: AXUIElement?
        var routingDelayedMixerHorizontal: AXUIElement?
        var routingDelayedMixerVertical: AXUIElement?
        var routingDelayedReceiverFocusWrites: [AXUIElement] = []
        var routingAction: (@Sendable (AXUIElement, String) -> Bool)?
        var peerHydrationSamples: [AXHelpers.StripHelpSamples] = []
        var peerHydrationFaultInjected = false
        var routingSetter: (@Sendable (AXUIElement, String, CFTypeRef) -> Bool?)?
        var routingMenuRename = false
        var routingNameReturn: (@Sendable () -> Bool)?
        var routingFocusMouse: AXMouseHelper.Runtime?
        var routingFocusHit: (@Sendable (AXUIElement, CGPoint) -> Result<AXUIElement?, AXHelpers.AXStatusError>)?
        var routingFocusClickEvents: [CGEventType] = []
        var routingFocusClickFault: String?
        var routingFocusHitReads = 0
        var routingOutputChannelStates: [String] = []
        var routingNameChannelStates: [String] = []
        var routingMenuNameOpens = 0
        var routingNameWrites: [String] = []
        var routingNameConfirms = 0
        var routingDocumentReads = 0
        var routingDocumentReadsAtNameEditorOpen: Int?
        var routingForeignFocusAtDocumentRead: Int?
        var routingDocumentReadsAtFirstNameWrite: Int?
        var routingDocumentReadsAtFirstNameConfirm: Int?
        var routingDestinationPresses = 0
        var routingMainOutputPresses = 0
        var canonicalOutputCaptureSelectionCount = 0
        var routingMenusAtFirstWrite: Int?
        var inputMenusAtDispatch: Int?
        var routingBeforeSendMenuOpens = 0
        var routingDecidingSendFaultInjected = false
        var routingDecidingLeafActionsRead = false
        var routingDecidingModeRead = false
        var routingDecidingFinalChoiceRead = false
        var routingBusLeafPresses: [Int] = []
        var routingCanonicalInputBuses: [Int] = []
        var routingCanonicalContradictedInputs: [Int] = []
        var routingSourceInputCancelledAtSelectionCount: Int?
        var routingSourceInputFreshHeaderChallenges = 0
        var routingChangedSendPublished = false
        var routingChangedPermissionControlWalks = 0
        var routingInputReadRenewalArmed = false
        var routingInputReadRenewed = false
        var routingInverseRenewedSendMenuOpens = 0
        var routingSelectionsAtInverseLeaf: Int?
        var routingForwardSelections: [Int] = []

        func expectMinimumInverseSourceChallenges() throws {
            let start = try #require(routingSelectionsAtInverseLeaf, "Reach the actual inverse leaf")
            let actual = Array(selections.dropFirst(start))
            #expect(actual.count == 2,
                "Keep one changed-strip challenge and the actual source return; optional peer discovery is finished")
            let first = actual.first, last = actual.last
            #expect(first != nil && first != 0)
            #expect(last == 0)
        }

        func expectCanonicalInverseMeasurements(_ body: [String: Any], measuringAssociations: Bool,
                                                singleWriterPopup: Bool) throws {
            if measuringAssociations {
                try expectMinimumInverseSourceChallenges()
                #expect(body["saga_state"] as? String == "fullyCompensated")
            }
            if singleWriterPopup {
                #expect(routingInputReadRenewed, "Reach the actual owned Input read that retired the source")
                #expect(routingInverseRenewedSendMenuOpens == 1,
                    "Keep the deciding inverse popup; do not first open and Cancel another checked Send popup")
                #expect(routingBusLeafPresses == [2, 1], "The actual forward and owned inverse must both run")
                #expect(body["saga_state"] as? String == "fullyCompensated")
            }
        }
        var routingNamedSendBeforeInputCount: Int?
        var routingNamedSendPreInputPeerNameReads = 0
        var routingNamedSendPostInputObserverReads = 0
        var measureNamedBusPreInput = false

        func observeNamedSendBeforeRead() {
            if measureNamedBusPreInput, routingNameWrites == ["Selected Canonical"],
               routingDestinationPresses == 0,
               SendRemovalSagaAdapter.requiredSendControl == nil {
                if let count = routingNamedSendBeforeInputCount {
                    if routingCanonicalInputBuses.count > count { routingNamedSendPostInputObserverReads += 1 }
                } else {
                    // End of the real independent before-Send read, after
                    // the actual name write and before the first Input read.
                    routingNamedSendBeforeInputCount = routingCanonicalInputBuses.count
                }
            }
        }

        func expectNamedSendInputFootprint() throws {
            guard measureNamedBusPreInput else { return }
            let count = try #require(routingNamedSendBeforeInputCount,
                "Reach the independent checked Send read after the actual name write")
            #expect(routingCanonicalInputBuses.count > count,
                "Reach actual Input acquisition after that independent Send read")
            #expect(routingNamedSendPreInputPeerNameReads == 0,
                "The renewed Input scope checks the complete footprint; do not duplicate it before acquisition")
            #expect(routingNamedSendPostInputObserverReads == 0,
                "Corroborate the actual independent before-state in the deciding writer's popup, without another observer popup")
        }
        var routingInputOpenDiscoveryStart: Int?
        var routingInputOpenDiscoveryCounts: [Int] = []
        var routingOutputOpenDiscoveryStart: Int?
        var routingOutputOpenDiscoveryCounts: [Int] = []
        var routingInputOpenWindowScans = 0
        var routingInputDiscoveryProbe: AXUIElement?
        var routingPopupReadFocusRetained = false
        var routingForeignHelpReads = 0
        var routingForeignHelpFirstStack: [String] = []
        var scrollToChangedOutput = false
        var scrollToMenuPresses = 0
        var scrollToViewportDriftEnabled = false
        var scrollToViewportShifted = false
        var routingModePresses = 0
        var routingBypassPresses = 0
        var routingBypassMenuOpens = 0
        var routingBypassMenuCancels = 0
        var routingBypassFinalValueReads = 0
        var routingBypassFinalCapabilityRead = false
        var routingBypassControlRenewalArmed = false
        var routingBypassPendingValue: Bool?
        var routingActionNames: (@Sendable (AXUIElement) -> Result<[String], AXHelpers.AXStatusError>?)?
        var routingLevelMouse: AXMouseHelper.Runtime?
        var routingLevelMoves = 0
        var creationForwardReceipt: String?
        var routingChildrenRead: (@Sendable (AXUIElement) -> Void)?
        var routingChildrenResult: (@Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError>?)?
        var routingLegacyChildrenRead: (@Sendable (AXUIElement) -> Void)?
        var routingRemovalPublications = 0
        var routingRemovedSend: AccessibilityChannel.RemovedSendObservation?
        var routingRemovalPermittedAtPublication: Bool?
        var routingIndependentSendReads = 0
        var routingOpenedOutputIndex: Int?
        var routingScalarControls: [AXUIElement] = []
        var routingClassifierHelpReads = 0
        var routingModeMarkReads = 0
        var routingClassifierControls: [AXUIElement] = []
        var routingWrongSourcePressed = false
        var expireRetainedCapture = false
        var captureExpiredAtCheckedSendDispatch = false
        var inspectionExpiredBeforeSendRead = false
        var routingNamePropagatedDuringInputRead = false
        var coupledGuardBarReads = 0
        var coupledGuardPopulationScans = 0
        var heldHeaderDiscoveryScans = 0
        var heldHeaderDiscoveryActive = false
        var coupledGuardPlayReads = 0
        var coupledGuardRecordReads = 0
        var coupledGuardCountDiscovery = false
        var measuringFootprintReads = false
        var footprintTransportCensuses: [ObjectIdentifier: Int] = [:]
        // Retain the actual request-local guards so object IDs cannot be reused
        // between separate footprint reads. These are test observations only.
        var footprintReads: [ObjectIdentifier: (guardOwner: AXHelpers.HelpReadGuard,
            record: Int, help: Int, names: Set<Int>, firstDocument: Int?)] = [:]
        var footprintDocumentReads = 0
        var footprintDocumentFaultAt: Int?
        var footprintDocumentFault = "foreign"
        var footprintDocumentInjected = false
        var footprintDocumentRestored = false
        var routingRead: (@Sendable (AXUIElement, String) -> Void)?
        var routingReadResult: (@Sendable (AXUIElement, String) -> Result<AnyObject?, AXHelpers.AXStatusError>?)?
        var routingSettableRead: (@Sendable (AXUIElement, String) -> Void)?
        var routingWindowListRead: (@Sendable () -> Void)?
        var routingNativePopupFrame: CGRect?
        var routingNativeApplicationFocusWrites = 0
        var inputForeignScopeHelpReads = 0
        var inputSetterDispatches = 0
        var inputReadAfterOutput = false
        var routingSelection: (@Sendable (Int) -> Void)?
        var sharedThirdStrip = false
        var thirdSharesOriginalStrip = false
        var thirdRetainsPreviousFocus = false
        var selectionKeepsPassiveRailFocus = false
        var selectionKeepsPassiveWindowFocus = false
        /// #1688: Logic can keep keyboard focus on the Mixer's own group across a selection.
        var selectionKeepsPassiveMixerFocus = false
        /// #1688: Logic re-creates a selected strip's AX element; the current element per index.
        var recreatedStrips: [Int: AXUIElement] = [:]
        var mixerSelectionWrites: [AXUIElement] = []
        var frontPID: pid_t = 4242
        var mixerSelection: (@Sendable (AXUIElement) -> Bool)?
        var selectionCapabilityMutated = false
        var postCapabilityReferenceReads = 0
        var selectedChildrenReads = 0
        var selectedChildrenReadsAtWrite = 0
        var associationStopReads = 0
        var associationStopReadsAtWrite = 0
        var routingLateScopeInjected = false
        var routingHeaderPresentationRefreshed = false
        var routingModeInspectionReads = 0
        var lateAssociationFocusSampled = false
        var lateAssociationFocusLanded = false
        var inputMenuPresses = 0
        var outputMenuPresses = 0
        var measureForwardOutputSampleTime = false
        var firstOutputMenuOpenAfterForwardWriteAt: Date?
        var forwardOutputSampledAt: Date?
        var matchingGoalContextID: ObjectIdentifier?
        var matchingAfterNameReads: Int?
        var matchingNameCancelTask: Task<CallTool.Result, Never>?
        var inputMenuCancels = 0
        var renewedOutputPresses = 0
        var renewedOutputCancels = 0
        var inputRetirementCensusLag = false
        var inputRetiredSourceReadable = false
        var inputRetirementCensusLagObserved = false
        var inputTransientGeometrySettled = false
        func setInputGeometry(top: CGFloat, renewed: Bool) {
            builder.setFrame(strips[0], x: 0, y: top, width: 100, height: 300)
            let source = renewed ? routingReplacement ?? strips[1] : strips[1]
            builder.setFrame(source, x: 100, y: top, width: 100, height: 300)
        }
        var inputMenuHadOwnedClaim = false
        var routingKnobReads = 0
        var routingKnobReadsAtLast = 0
        var routingGateLoss: (@Sendable () -> Void)?
        var inputSagaForwardVerified = false
        var inputInverseLeafObserved = false
        var inputInverseDocumentRead = false
        var inputInverseDescriptionRead = false
        var inputInverseDocumentCandidates = 0
        var inputInverseReadSequence = 0
        var inputInverseLastDocument = 0
        var inputInverseLastInput = 0
        var inputInverseScopeOrderedAtWrite = false
        var inputPreviousReadWasDescription = false
        var presentationCensusReads = 0
        var unstablePopulationNameReads = 0
        var passivePermissionSelectionReads = 0
        var passivePermissionFocusReads = 0
        var passivePermissionArmed = false

        func installLaterOutputProbe(original: AXUIElement, renewed: AXUIElement) {
            let oldOutput = builder.element(1_965_990), renewedOutput = builder.element(1_965_991)
            let root = builder.element(1_965_992), parent = builder.element(1_965_993)
            let menu = builder.element(1_965_994), echo = builder.element(1_965_995), leaf = builder.element(1_965_996)
            for control in [oldOutput, renewedOutput] {
                builder.setButton(control, description: "Stereo Output",
                    help: "Output slot. Choose the channel strip output destination.", x: 0, y: 0, width: 1, height: 1)
                builder.setChildren(control, []); builder.setActionNames(control, [kAXPressAction as String])
            }
            builder.setChildren(original, builder.makeAXRuntime().children(original) + [oldOutput])
            builder.setChildren(renewed, builder.makeAXRuntime().children(renewed) + [renewedOutput])
            for item in [root, menu] { builder.setRole(item, kAXMenuRole as String) }
            for (item, title) in [(echo, "Stereo Output"), (parent, "Output"), (leaf, "Stereo Output")] {
                builder.setRole(item, kAXMenuItemRole as String)
                builder.setAttribute(item, kAXTitleAttribute as String, title)
                builder.setChildren(item, [])
            }
            for item in [echo, leaf] { builder.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            builder.setChildren(menu, [leaf]); builder.setChildren(parent, [menu])
            builder.setChildren(root, [echo, parent]); builder.setActionNames(root, [kAXCancelAction as String])
            let inputAction = routingAction
            routingAction = { [self] element, action in
                if CFEqual(element, builder.element(1_965_991)), action == kAXPressAction as String {
                    guard let current = routingReplacement else {
                        Issue.record("Read the actual replacement only after owned input renewal")
                        return false
                    }
                    renewedOutputPresses += 1
                    builder.setChildren(mixer, [strips[0], current, builder.element(1_965_992)])
                    return true
                }
                if CFEqual(element, builder.element(1_965_992)), action == kAXCancelAction as String,
                   let current = routingReplacement {
                    renewedOutputCancels += 1
                    builder.setChildren(mixer, [strips[0], current])
                    return true
                }
                if CFEqual(element, builder.element(1_965_990)) {
                    Issue.record("The retired output control must never be used")
                    return false
                }
                return inputAction?(element, action) ?? false
            }
        }

        /// The strip name field for a strip index. The first ids keep their historical values;
        /// a large session (#1688) uses a separate range so no id collides with other controls.
        func nameFieldID(_ index: Int) -> Int { index < 4 ? 1_965_710 + index : 1_992_000 + index }

        init(withViewport: Bool = false, fourTracks: Bool = false, trackCount: Int? = nil,
             extraMixerStrips: Int = 0) throws {
            let folder = try TestScratch.directory("965-selection-", suffix: ".logicx")
            scratch = folder
            bundle = folder.url
            app = builder.element(1_965_700)
            window = builder.element(1_965_701)
            rail = builder.element(1_965_702)
            mixer = builder.element(1_965_703)
            var extraHeaders: [AXUIElement] = [], extraStrips: [AXUIElement] = []
            for index in 4..<max(4, trackCount ?? 0) {
                extraHeaders.append(builder.element(1_990_000 + index))
                extraStrips.append(builder.element(1_991_000 + index))
            }
            for index in 0..<extraMixerStrips {
                extraStrips.append(builder.element(1_995_000 + index))
            }
            headers = [builder.element(1_965_704), builder.element(1_965_705)]
                + (fourTracks || (trackCount ?? 0) > 2 ? [builder.element(1_965_760), builder.element(1_965_761)] : [])
                + extraHeaders
            strips = [builder.element(1_965_706), builder.element(1_965_707)]
                + (fourTracks || (trackCount ?? 0) > 2 ? [builder.element(1_965_770), builder.element(1_965_771)] : [])
                + extraStrips
            scroll = builder.element(1_965_708)
            builder.setRole(window, kAXWindowRole as String)
            builder.setAttribute(window, kAXTitleAttribute as String, "Selection fixture - Tracks")
            builder.setAttribute(window, kAXDocumentAttribute as String, bundle.absoluteString)
            builder.setAttribute(app, kAXWindowsAttribute as String, [window])
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            builder.setAttribute(app, kAXFocusedWindowAttribute as String, window)
            builder.setAttribute(app, kAXFrontmostAttribute as String, true)
            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, strips[1])
            builder.setRole(rail, kAXListRole as String)
            builder.setAttribute(rail, kAXIdentifierAttribute as String, "Track Headers")
            builder.setAttributeSettable(rail, kAXSelectedChildrenAttribute as String, true)
            builder.setRole(mixer, kAXGroupRole as String)
            builder.setAttribute(mixer, kAXIdentifierAttribute as String, "Mixer")
            for (index, header) in headers.enumerated() {
                builder.setRole(header, kAXLayoutItemRole as String)
                builder.setAttribute(header, kAXTitleAttribute as String, "Duplicate")
                builder.setAttribute(header, kAXSelectedAttribute as String, index == 0)
                builder.setChildren(header, [])
            }
            for (index, strip) in strips.enumerated() {
                builder.setRole(strip, kAXLayoutItemRole as String)
                builder.setAttribute(strip, kAXNumberOfCharactersAttribute as String, 0)
                builder.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
                let name = builder.element(nameFieldID(index))
                builder.setRole(name, kAXTextFieldRole as String)
                builder.setAttribute(name, kAXDescriptionAttribute as String, "Name")
                builder.setAttribute(name, kAXValueAttribute as String, "Duplicate")
                builder.setChildren(strip, [name])
            }
            builder.setChildren(rail, headers)
            builder.setChildren(mixer, strips)
            let bar = builder.element(1_965_720)
            let play = builder.element(1_965_721)
            let record = builder.element(1_965_722)
            builder.setRole(bar, kAXGroupRole as String)
            builder.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
            for (control, title) in [(play, "Play"), (record, "Record")] {
                builder.setRole(control, kAXCheckBoxRole as String)
                builder.setAttribute(control, kAXTitleAttribute as String, title)
                builder.setAttribute(control, kAXValueAttribute as String, 0)
                builder.setChildren(control, [])
            }
            builder.setChildren(bar, [play, record])
            builder.setRole(scroll, kAXScrollBarRole as String)
            builder.setAttribute(scroll, kAXValueAttribute as String, NSNumber(value: 0.8))
            builder.setAttributeSettable(scroll, kAXValueAttribute as String, true)
            builder.setChildren(scroll, [])
            builder.setChildren(window, [rail, mixer, bar] + (withViewport ? [scroll] : []))
        }

        // Test callbacks can retain the fixture after the test has finished.
        func removeBundle() {
            scratch?.remove()
            scratch = nil
        }

        deinit { removeBundle() }

        func configureDelayedReceiverMixerGeometry() {
            let owner = builder.element(1_973_090)
            let horizontal = builder.element(1_973_151), horizontalThumb = builder.element(1_973_152)
            let vertical = builder.element(1_973_153), verticalThumb = builder.element(1_973_154)
            let foreignHorizontal = builder.element(1_973_155)
            let foreignHorizontalThumb = builder.element(1_973_156)
            let foreignVertical = builder.element(1_973_157)
            let foreignVerticalThumb = builder.element(1_973_158)
            builder.setFrame(window, x: 0, y: 0, width: 400, height: 400)
            builder.setFrame(owner, x: 0, y: 0, width: 400, height: 400)
            builder.setFrame(mixer, x: 0, y: 0, width: 400, height: 400)
            func configureAxis(_ control: AXUIElement, thumb: AXUIElement,
                               orientation: String, frame: CGRect, thumbFrame: CGRect) {
                builder.setRole(control, kAXScrollBarRole as String)
                builder.setAttribute(control, kAXOrientationAttribute as String, orientation)
                builder.setAttribute(control, kAXWindowAttribute as String, window)
                builder.setAttribute(control, kAXParentAttribute as String, owner)
                builder.setAttribute(control, kAXValueAttribute as String, NSNumber(value: 0.25))
                builder.setAttributeSettable(control, kAXValueAttribute as String, true)
                builder.setFrame(control, x: frame.minX, y: frame.minY,
                    width: frame.width, height: frame.height)
                builder.setRole(thumb, kAXValueIndicatorRole as String)
                builder.setAttribute(thumb, kAXWindowAttribute as String, window)
                builder.setFrame(thumb, x: thumbFrame.minX, y: thumbFrame.minY,
                    width: thumbFrame.width, height: thumbFrame.height)
                builder.setChildren(control, [thumb]); builder.setChildren(thumb, [])
            }
            let horizontalFrame = CGRect(x: 0, y: 383, width: 400, height: 17)
            let horizontalThumbFrame = CGRect(x: 30, y: 384, width: 280, height: 15)
            let verticalFrame = CGRect(x: 383, y: 0, width: 17, height: 400)
            let verticalThumbFrame = CGRect(x: 384, y: 30, width: 15, height: 300)
            configureAxis(horizontal, thumb: horizontalThumb,
                orientation: kAXHorizontalOrientationValue as String,
                frame: horizontalFrame, thumbFrame: horizontalThumbFrame)
            configureAxis(vertical, thumb: verticalThumb,
                orientation: kAXVerticalOrientationValue as String,
                frame: verticalFrame, thumbFrame: verticalThumbFrame)
            configureAxis(foreignHorizontal, thumb: foreignHorizontalThumb,
                orientation: kAXHorizontalOrientationValue as String,
                frame: horizontalFrame, thumbFrame: horizontalThumbFrame)
            configureAxis(foreignVertical, thumb: foreignVerticalThumb,
                orientation: kAXVerticalOrientationValue as String,
                frame: verticalFrame, thumbFrame: verticalThumbFrame)
            for (index, strip) in strips.enumerated() {
                builder.setFrame(strip, x: CGFloat(index) * 100, y: 50, width: 100, height: 300)
            }
            routingDelayedMixerOwner = owner
            routingDelayedMixerHorizontal = horizontal
            routingDelayedMixerVertical = vertical
            routingFocusHit = { [self] _, point in
                if point.y > 380 {
                    if routingDelayedReceiverGeometryFault == "missing_horizontal" { return .success(nil) }
                    return .success(routingDelayedReceiverGeometryInjected
                        && routingDelayedReceiverGeometryFault == "horizontal_control"
                        ? foreignHorizontalThumb : horizontalThumb)
                }
                if point.x > 380 {
                    if routingDelayedReceiverGeometryFault == "missing_vertical" { return .success(nil) }
                    return .success(routingDelayedReceiverGeometryInjected
                        && routingDelayedReceiverGeometryFault == "vertical_control"
                        ? foreignVerticalThumb : verticalThumb)
                }
                return .success(nil)
            }
        }

        func injectDelayedReceiverMixerGeometryFault() {
            guard let fault = routingDelayedReceiverGeometryFault,
                  !fault.hasPrefix("missing"), !routingDelayedReceiverGeometryInjected else { return }
            routingDelayedReceiverGeometryInjected = true
            switch fault {
            case "horizontal_control", "vertical_control": break
            case "horizontal_value":
                builder.setAttribute(routingDelayedMixerHorizontal!, kAXValueAttribute as String,
                    NSNumber(value: 0.75))
            case "vertical_value":
                builder.setAttribute(routingDelayedMixerVertical!, kAXValueAttribute as String,
                    NSNumber(value: 0.75))
            case "horizontal_frame":
                builder.setFrame(routingDelayedMixerHorizontal!, x: 1, y: 383, width: 399, height: 17)
            case "vertical_frame":
                builder.setFrame(routingDelayedMixerVertical!, x: 384, y: 0, width: 16, height: 400)
            case "layout":
                builder.setFrame(mixer, x: 5, y: 0, width: 400, height: 400)
            default:
                Issue.record("Unknown delayed Mixer geometry fault")
            }
        }

        func logic() -> AXLogicProElements.Runtime {
            let base = builder.makeLogicRuntime(appElement: app,
                attributeValueHandler: { [self] element, attribute in
                    if CFEqual(element, app), [kAXMainWindowAttribute as String, kAXFocusedWindowAttribute as String].contains(attribute) {
                        if activeBulkAttributes == nil { windowCustodySingleReads += 1 }
                        if activeBulkAttributes == nil || activeBulkAttributes == [kAXMainWindowAttribute as String, kAXFocusedWindowAttribute as String] {
                            if windowCustodyFault == "absent" { return .some(nil) }
                            if windowCustodyFault == "main_type", attribute == kAXMainWindowAttribute as String { return .some(NSNumber(value: 0)) }
                            if windowCustodyFault == "focused_type", attribute == kAXFocusedWindowAttribute as String { return .some(NSNumber(value: 0)) }
                            if windowCustodyFault == "foreign_main", attribute == kAXMainWindowAttribute as String { return .some(builder.element(1_965_999)) }
                            if windowCustodyFault == "foreign_focused", attribute == kAXFocusedWindowAttribute as String { return .some(builder.element(1_965_999)) }
                            if windowCustodyFault == "late_document", attribute == kAXFocusedWindowAttribute as String {
                                builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            }
                        }
                    }
                    if CFEqual(element, window), attribute == kAXHelpAttribute as String { presentationCensusReads += 1 }
                    if measuringFootprintReads, !routingNameWrites.isEmpty,
                       let guardian = AXHelpers.HelpReadGuard.current {
                        let key = ObjectIdentifier(guardian)
                        var sample = footprintReads[key] ?? (guardian, 0, 0, [], nil)
                        if CFEqual(element, window), attribute == kAXDocumentAttribute as String {
                            footprintDocumentReads += 1
                            sample.firstDocument = sample.firstDocument ?? footprintDocumentReads
                            if footprintDocumentReads == footprintDocumentFaultAt {
                                footprintDocumentInjected = true
                                switch footprintDocumentFault {
                                case "foreign": builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                case "missing": builder.removeAttribute(window, kAXDocumentAttribute as String)
                                case "malformed": builder.setAttribute(window, kAXDocumentAttribute as String, NSNumber(value: 7))
                                default: Issue.record("Unknown footprint document fault")
                                }
                            }
                        }
                        if footprintDocumentInjected, !footprintDocumentRestored,
                           CFEqual(element, builder.element(1_971_400)), attribute == kAXDescriptionAttribute as String {
                            // The foreign/unknown scope survives until extraction
                            // actually starts; the old first-row full check sees it.
                            builder.setAttribute(window, kAXDocumentAttribute as String, bundle.absoluteString)
                            footprintDocumentRestored = true
                        }
                        if attribute == kAXHelpAttribute as String { sample.help += 1 }
                        if attribute == kAXValueAttribute as String {
                            if CFEqual(element, builder.element(1_965_722)) { sample.record += 1 }
                            for index in strips.indices where CFEqual(element, builder.element(nameFieldID(index))) {
                                sample.names.insert(index)
                            }
                        }
                        footprintReads[key] = sample
                    }
                    routingRead?(element, attribute)
                    if fault == "transient_viewport_entry", selections.count == 1,
                       !transientViewportEntryInjected {
                        if CFEqual(element, scroll), attribute == kAXValueAttribute as String {
                            transientViewportEntryObserved = true
                        }
                        if transientViewportEntryObserved, CFEqual(element, app),
                           attribute == kAXFocusedUIElementAttribute as String {
                            transientViewportEntryArmed = true
                        }
                    }
                    if measureNamedBusPreInput, let count = routingNamedSendBeforeInputCount,
                       routingCanonicalInputBuses.count == count,
                       CFEqual(element, builder.element(1_965_710)), attribute == kAXValueAttribute as String {
                        routingNamedSendPreInputPeerNameReads += 1
                    }
                    if routingInputOpenDiscoveryStart != nil,
                       routingInputDiscoveryProbe.map({ CFEqual(element, $0) }) == true,
                       attribute == kAXRoleAttribute as String, activeBulkAttributes == nil {
                        routingInputOpenWindowScans += 1
                    }
                    if routingScalarControls.contains(where: { CFEqual($0, element) }),
                       [kAXValueAttribute as String, kAXMinValueAttribute as String, kAXMaxValueAttribute as String].contains(attribute) {
                        return .some(builder.attributeValue(element, attribute) as AnyObject?)
                    }
                    if CFEqual(element, scroll), selections.count == 1 {
                        if attribute == kAXRoleAttribute as String {
                            zoomRoleReadsAfterSelection += 1
                            if zoomRoleReadsAfterSelection == zoomRoleFaultAtRead {
                                transientZoomRoleObserved = true
                                return .some(kAXTextFieldRole as NSString)
                            }
                        }
                        if attribute == kAXValueAttribute as String, zoomRoleReadsAtFirstValue == nil {
                            zoomRoleReadsAtFirstValue = zoomRoleReadsAfterSelection
                        }
                    }
                    if CFEqual(element, scroll), attribute == kAXValueAttribute as String, selections.count == 2 {
                        viewportReadsAfterSelection += 1
                        if viewportFaultAtRead == viewportReadsAfterSelection {
                            viewportFaultInjected = true
                            if fault == "scroll_document" { builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                            if fault == "scroll_focus" { builder.setAttribute(app, kAXFocusedUIElementAttribute as String, builder.element(1_965_730)) }
                            if fault == "scroll_playback" { builder.setAttribute(builder.element(1_965_721), kAXValueAttribute as String, 1) }
                            if fault == "scroll_cancel" { withUnsafeCurrentTask { $0?.cancel() } }
                            if fault == "scroll_reference" { referenceCurrent = false }
                            if fault == "scroll_replacement" {
                                let replacement = builder.element(1_965_741)
                                builder.setRole(replacement, kAXScrollBarRole as String)
                                builder.setAttribute(replacement, kAXValueAttribute as String, NSNumber(value: 0.1))
                                builder.setChildren(replacement, [])
                                builder.setChildren(window, [rail, mixer, builder.element(1_965_720), replacement])
                            }
                            if fault == "scroll_newer" {
                                builder.setAttribute(scroll, attribute, NSNumber(value: 0.6))
                                return .some(NSNumber(value: 0.6))
                            }
                        }
                    }
                    if fault == "post_restore_selection_missing" || fault == "post_restore_selection_malformed",
                       selections == [1, 0], CFEqual(element, headers[1]) {
                        if attribute == kAXTitleAttribute as String { loseNextSelectionRead = true }
                        if attribute == kAXSelectedAttribute as String, loseNextSelectionRead {
                            loseNextSelectionRead = false
                            postRestoreSelectionFaults += 1
                            return fault == "post_restore_selection_missing" ? .some(nil) : .some(NSNumber(value: 2))
                        }
                    }
                    if CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String,
                       selections.count < 2 {
                        focusReadsBeforeWrite[selections.count] += 1
                        if scopeLossPhase == selections.count, scopeLossRead == focusReadsBeforeWrite[selections.count] {
                            scopeLossInjected = true
                            if fault == "final_focus_document" {
                                builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            } else if fault == "final_focus_window" {
                                let foreign = builder.element(1_965_740)
                                builder.setAttribute(app, kAXMainWindowAttribute as String, foreign)
                                builder.setAttribute(app, kAXFocusedWindowAttribute as String, foreign)
                            }
                            // Still return the expected held focus. Its deciding
                            // read changed scope after the prior scope validation.
                        }
                    }
                    if fault == "delayed_own_focus", selections.count == 1,
                       CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String, !delayedOwnFocusRead {
                        delayedOwnFocusRead = true
                        return .some(strips[1])
                    }
                    if let until = delayedOwnFocusUntil, ContinuousClock.now < until,
                       selections.count == 1, CFEqual(element, app),
                       attribute == kAXFocusedUIElementAttribute as String {
                        return .some(strips[1])
                    }
                    if fault == "transient_foreign_focus", selections.count == 1,
                       CFEqual(element, app), attribute == kAXFocusedUIElementAttribute as String, !transientForeignRead {
                        transientForeignRead = true
                        return .some(builder.element(1_965_730))
                    }
                    return nil
                }, attributeValueResultHandler: { [self] element, attribute in
                    if let result = routingReadResult?(element, attribute) { return result }
                    if fault == "transient_post_inverse_viewport",
                       selections == [1, 2, 3, 0], CFEqual(element, scroll),
                       attribute == kAXValueAttribute as String {
                        postInverseViewportReads += 1
                        if postInverseViewportReads == 2 {
                            postInverseViewportFailureInjected = true
                            return .failure(.init(raw: AXError.cannotComplete.rawValue))
                        }
                    }
                    if fault == "transient_viewport_entry", transientViewportEntryArmed,
                       !transientViewportEntryInjected, CFEqual(element, scroll),
                       attribute == kAXValueAttribute as String {
                        transientViewportEntryInjected = true
                        transientViewportEntryArmed = false
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if fault == "selected_child_unreadable", CFEqual(element, mixer),
                       attribute == kAXSelectedChildrenAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    if routingOtherReplacement != nil, CFEqual(element, strips[0]) {
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                    if routingReplacement != nil, !inputRetiredSourceReadable, CFEqual(element, strips[1]) {
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                    if let volatileSlider, CFEqual(element, volatileSlider), !selections.isEmpty,
                       attribute == kAXDescriptionAttribute as String {
                        return .failure(.init(raw: AXError.cannotComplete.rawValue))
                    }
                    let isReplacement = routingReplacement.map { CFEqual($0, element) } == true
                        || routingOtherReplacement.map { CFEqual($0, element) } == true
                    if strips.contains(where: { CFEqual($0, element) }) || isReplacement,
                       attribute == kAXValueAttribute as String || attribute == kAXSelectedTextAttribute as String {
                        if fault == "transient_editor", selections.count == 1,
                           CFEqual(element, strips[0]), attribute == kAXValueAttribute as String, !transientEditorRead {
                            transientEditorRead = true
                            return .success("Editing" as NSString)
                        }
                        return .failure(.init(raw: AXError.noValue.rawValue))
                    }
                    return nil
                },
                childrenHandler: { [self] element in
                    routingLegacyChildrenRead?(element)
                    return nil
                }, childrenResultHandler: { [self] element in
                    routingChildrenRead?(element)
                    if let result = routingChildrenResult?(element) { return result }
                    if measuringFootprintReads, !routingNameWrites.isEmpty,
                       CFEqual(element, builder.element(1_965_720)),
                       let guardian = AXHelpers.HelpReadGuard.current {
                        footprintTransportCensuses[ObjectIdentifier(guardian), default: 0] += 1
                    }
                    guard inputRetirementCensusLag, CFEqual(element, mixer) else { return nil }
                    inputRetirementCensusLag = false
                    inputRetirementCensusLagObserved = true
                    return .success(strips)
                },
                setAttributeHandler: { [self] element, attribute, value in
                    if let handled = routingSetter?(element, attribute, value) { return handled }
                    let isRoutingReplacement = routingReplacement.map { CFEqual($0, element) } == true
                        || routingOtherReplacement.map { CFEqual($0, element) } == true
                    if strips.contains(where: { CFEqual($0, element) }) || isRoutingReplacement
                        || CFEqual(element, rail),
                       attribute == kAXFocusedAttribute as String {
                        cleanupTransportReadsAtWrite = cleanupTransportReads
                        focusRestorationWrites.append(element)
                        if isRoutingReplacement, routingDelayedReceiverFocusFault != nil {
                            routingDelayedReceiverFocusWrites.append(element)
                            if routingDelayedReceiverFocusFault == "ack_only" { return true }
                            if routingDelayedReceiverFocusFault == "foreign_focus" {
                                let foreign = builder.element(1_973_146)
                                builder.setRole(foreign, kAXGroupRole as String)
                                builder.setAttribute(foreign, kAXWindowAttribute as String, window)
                                builder.setChildren(foreign, [])
                                builder.setAttribute(app, kAXFocusedUIElementAttribute as String, foreign)
                                return true
                            }
                        } else if isRoutingReplacement {
                            routingDelayedReceiverFocusWrites.append(element)
                        }
                        if selectedFocusAckOnly, strips.contains(where: { CFEqual($0, element) }) {
                            return true
                        }
                        if focusRestorationAckOnly { return true }
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, element)
                        return true
                    }
                    if CFEqual(element, scroll), attribute == kAXValueAttribute as String,
                       let number = value as? NSNumber {
                        scrollWrites.append(number.doubleValue)
                        inverseValueReadCount = viewportReadsAfterSelection
                        if fault == "scroll_no_effect" { return true }
                        builder.setAttribute(scroll, attribute, number)
                        return true
                    }
                    if CFEqual(element, mixer), attribute == kAXSelectedChildrenAttribute as String,
                       let chosen = value as? [AXUIElement], chosen.count == 1 {
                        mixerSelectionWrites.append(chosen[0])
                        return mixerSelection?(chosen[0]) ?? false
                    }
                    guard CFEqual(element, rail), attribute == kAXSelectedChildrenAttribute as String,
                          let chosen = value as? [AXUIElement], chosen.count == 1,
                          let index = headers.firstIndex(where: { CFEqual($0, chosen[0]) }) else {
                        Issue.record("only exact held rail selection is authorized"); return false
                    }
                    selections.append(index)
                    if selections.count == 1, let delay = delayedOwnFocusDuration {
                        delayedOwnFocusUntil = ContinuousClock.now.advanced(by: delay)
                    }
                    let previousFocus = builder.attributeValue(app, kAXFocusedUIElementAttribute as String)
                    routingSelection?(index)
                    if fault == "no_op" { return true }
                    for (row, header) in headers.enumerated() {
                        builder.setAttribute(header, kAXSelectedAttribute as String, row == index)
                    }
                    if fault == "coupled_stack", index == 0 {
                        builder.setAttribute(headers[1], kAXSelectedAttribute as String, true)
                    }
                    // The actual physical relationship is deliberately not positional.
                    let selectedStrip = index == 0 ? routingReplacement ?? recreatedStrips[1] ?? strips[1]
                            : index == 1 ? routingOtherReplacement ?? recreatedStrips[0] ?? strips[0]
                                : index >= 4 ? recreatedStrips[index] ?? strips[index]
                                : strips[index == 2 ? (thirdSharesOriginalStrip ? 1 : sharedThirdStrip ? 0 : 3) : 2]
                    builder.setAttribute(app, kAXFocusedUIElementAttribute as String, selectedStrip)
                    if publishesMixerSelection || selectionKeepsPassiveRailFocus ||
                        selectionKeepsPassiveMixerFocus || selectionKeepsPassiveWindowFocus {
                        builder.setAttribute(mixer, kAXSelectedChildrenAttribute as String, [selectedStrip])
                    }
                    if selectionKeepsPassiveRailFocus {
                        if let previousFocus, CFEqual(previousFocus as AnyObject, rail) {
                            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, rail)
                        }
                    }
                    if selectionKeepsPassiveMixerFocus {
                        if let previousFocus, let owner = routingDelayedMixerOwner,
                           CFEqual(previousFocus as AnyObject, owner) {
                            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, owner)
                        }
                    }
                    if selectionKeepsPassiveWindowFocus {
                        if let previousFocus, CFEqual(previousFocus as AnyObject, window) {
                            builder.setAttribute(app, kAXFocusedUIElementAttribute as String, window)
                        }
                    }
                    if index == 2, thirdRetainsPreviousFocus, let previousFocus {
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, previousFocus)
                    }
                    if index == 0, fault == "restore_retains_held_focus", let previousFocus {
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, previousFocus)
                    }
                    if fault == "selection_scroll" || fault?.hasPrefix("scroll_") == true {
                        // Native R11: restoring the selected header/focused strip did
                        // not restore the Tracks scrollbar's original value.
                        builder.setAttribute(scroll, kAXValueAttribute as String, NSNumber(value: 0.1))
                    }
                    if selections.count == 1 {
                        if fault == "foreign_focus" { builder.setAttribute(app, kAXFocusedUIElementAttribute as String, builder.element(1_965_730)) }
                        if fault == "unchanged_focus" { builder.setAttribute(app, kAXFocusedUIElementAttribute as String, strips[1]) }
                        if fault == "document" { builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx") }
                        if fault == "header_replacement" {
                            let replacement = builder.element(1_965_731)
                            builder.setRole(replacement, kAXLayoutItemRole as String)
                            builder.setAttribute(replacement, kAXTitleAttribute as String, "Duplicate")
                            builder.setAttribute(replacement, kAXSelectedAttribute as String, true)
                            builder.setChildren(replacement, [])
                            builder.setChildren(rail, [headers[0], replacement])
                        }
                        if fault == "strip_replacement" {
                            let replacement = builder.element(1_965_732)
                            builder.setRole(replacement, kAXLayoutItemRole as String)
                            builder.setChildren(replacement, [])
                            builder.setChildren(mixer, [replacement, strips[1]])
                        }
                        if fault == "playback" { builder.setAttribute(builder.element(1_965_721), kAXValueAttribute as String, 1) }
                        if fault == "header_name" { builder.setAttribute(headers[index], kAXTitleAttribute as String, "Changed during selection") }
                        if fault == "strip_name", let name = builder.makeAXRuntime().children(strips[1 - index]).first {
                            builder.setAttribute(name, kAXValueAttribute as String, "Changed during selection")
                        }
                    }
                    if selections.count == 2, fault == "restore_foreign_focus" {
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, builder.element(1_965_730))
                    }
                    return true
                }, performActionHandler: { [self] element, action in
                    if let routingAction { return routingAction(element, action) }
                    Issue.record("no action fallback"); return false
                },
                executeAppleScript: { _ in Issue.record("no scripts"); return .error("forbidden") })
            let configuredAX: AXHelpers.Runtime
            if useBulkReads {
                configuredAX = AXHelpers.Runtime(axApp: base.ax.axApp, attributeValue: base.ax.attributeValue,
                    attributeIsSettable: base.ax.attributeIsSettable, setAttributeValue: base.ax.setAttributeValue,
                    children: base.ax.children, performAction: base.ax.performAction, childCount: base.ax.childCount,
                    actionNames: base.ax.actionNames, actionNamesResult: { [self] element in
                        routingActionNames?(element) ?? AXHelpers.getActionNamesResult(element, runtime: base.ax)
                    },
                    childrenResult: base.ax.childrenResult, attributeValueResult: base.ax.attributeValueResult,
                    performActionResult: base.ax.performActionResult,
                    elementAtPosition: routingFocusHit ?? base.ax.elementAtPosition,
                    attributeValuesResult: { [self] element, attributes in
                        batchReadCalls += 1
                        // #1677 review: the strict Mixer census batches the role alone, then these
                        // four; this second shape is the one only that census asks the window for.
                        if CFEqual(element, window), attributes == [kAXIdentifierAttribute,
                            kAXDescriptionAttribute, kAXTitleAttribute, kAXChildrenAttribute] as [String] {
                            coupledGuardPopulationScans += 1
                        }
                        activeBulkAttributes = attributes
                        defer { activeBulkAttributes = nil }
                        if CFEqual(element, app), attributes == [kAXFocusedUIElementAttribute,
                            kAXMainWindowAttribute, kAXFocusedWindowAttribute] as [String] {
                            passiveFinalAppTupleReads += 1
                            let foreign = builder.element(1_965_999)
                            switch passiveFinalAppTupleFault {
                            case "failure": return .failure(.init(raw: AXError.cannotComplete.rawValue))
                            case "short": return .success([strips[1], window])
                            case "focus_type": return .success([NSNumber(value: 0), window, window])
                            case "main_type": return .success([strips[1], NSNumber(value: 0), window])
                            case "window_type": return .success([strips[1], window, NSNumber(value: 0)])
                            case "foreign_focus": return .success([foreign, window, window])
                            case "foreign_main": return .success([strips[1], foreign, window])
                            case "foreign_window": return .success([strips[1], window, foreign])
                            case "null_fallback": return .success([NSNull(), NSNull(), NSNull()])
                            case "absent":
                                var error = AXError.noValue
                                guard let wrapped = AXValueCreate(.axError, &error) else {
                                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                                }
                                return .success([wrapped, window, window])
                            case "late_document":
                                builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                                return .success([strips[1], window, window])
                            default: break
                            }
                        }
                        if CFEqual(element, app), attributes == [kAXMainWindowAttribute as String, kAXFocusedWindowAttribute as String] {
                            windowCustodyBatchCalls += 1
                            if windowCustodyFault == "failure" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                            if windowCustodyFault == "short" { return .success([window]) }
                        }
                        let scopeBatch = CFEqual(element, window)
                            && attributes == [kAXTitleAttribute as String, kAXDocumentAttribute as String]
                        if scopeBatch {
                            windowScopeBatchCalls += 1
                            switch windowScopeBatchFault {
                            case "failure": return .failure(.init(raw: AXError.cannotComplete.rawValue))
                            case "short": return .success(["Selection fixture - Tracks" as NSString])
                            case "title_type": return .success([NSNumber(value: 0), bundle.absoluteString as NSString])
                            case "document_type": return .success(["Selection fixture - Tracks" as NSString, NSNumber(value: 0)])
                            case "foreign_title": return .success(["Foreign - Tracks" as NSString, bundle.absoluteString as NSString])
                            case "foreign_document": return .success(["Selection fixture - Tracks" as NSString, "file:///tmp/Foreign.logicx" as NSString])
                            default: break
                            }
                        }
                        if attributes == [kAXChildrenAttribute as String, kAXParentAttribute as String] {
                            reciprocalPathBatchCalls += 1
                            if CFEqual(element, builder.element(1_965_720)), let pathBatchFault {
                                if pathBatchFault == "unreadable" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                                if pathBatchFault == "malformed_children" { return .success(["not children" as NSString, window]) }
                                if pathBatchFault == "foreign_children" { return .success([[] as CFArray, window]) }
                                if pathBatchFault == "malformed_parent" { return .success([[builder.element(1_965_721), builder.element(1_965_722)] as CFArray, "not parent" as NSString]) }
                            }
                        }
                        var values: [AnyObject] = []
                        for attribute in attributes {
                            let reading: Result<AnyObject?, AXHelpers.AXStatusError>
                            if attribute == kAXChildrenAttribute as String {
                                reading = AXHelpers.childrenResult(element, runtime: base.ax).map { $0 as CFArray }
                            } else {
                                reading = AXHelpers.getAttributeResult(element, attribute, runtime: base.ax)
                            }
                            switch reading {
                            case .success(let value): values.append(value ?? NSNull())
                            case .failure(let error):
                                var nativeError = AXError(rawValue: error.raw) ?? .cannotComplete
                                guard let wrapped = AXValueCreate(.axError, &nativeError) else { return .failure(error) }
                                values.append(wrapped)
                            }
                        }
                        if scopeBatch, windowScopeBatchFault == "document_after_batch" {
                            builder.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        }
                        return .success(values)
                    })
            } else if let routingFocusHit {
                configuredAX = AXHelpers.Runtime(axApp: base.ax.axApp, attributeValue: base.ax.attributeValue,
                    attributeIsSettable: base.ax.attributeIsSettable, setAttributeValue: base.ax.setAttributeValue,
                    children: base.ax.children, performAction: base.ax.performAction, childCount: base.ax.childCount,
                    actionNames: base.ax.actionNames, actionNamesResult: base.ax.actionNamesResult,
                    childrenResult: base.ax.childrenResult, attributeValueResult: base.ax.attributeValueResult,
                    performActionResult: base.ax.performActionResult, elementAtPosition: routingFocusHit)
            } else { configuredAX = base.ax }
            let ax: AXHelpers.Runtime
            if routingSettableRead != nil {
                ax = AXHelpers.Runtime(axApp: configuredAX.axApp, attributeValue: configuredAX.attributeValue,
                    attributeIsSettable: { [self] element, attribute in
                        routingSettableRead?(element, attribute)
                        return configuredAX.attributeIsSettable(element, attribute)
                    }, setAttributeValue: configuredAX.setAttributeValue,
                    children: configuredAX.children, performAction: configuredAX.performAction,
                    childCount: configuredAX.childCount, actionNames: configuredAX.actionNames,
                    actionNamesResult: configuredAX.actionNamesResult,
                    childrenResult: configuredAX.childrenResult,
                    attributeValueResult: configuredAX.attributeValueResult,
                    performActionResult: configuredAX.performActionResult,
                    elementAtPosition: configuredAX.elementAtPosition,
                    attributeValuesResult: configuredAX.attributeValuesResult,
                    helpReadsAreGuarded: configuredAX.helpReadsAreGuarded)
            } else { ax = configuredAX }
            let logic = AXLogicProElements.Runtime(logicProPID: { 4242 }, ax: ax,
                executeAppleScript: { _ in Issue.record("no scripts"); return .error("forbidden") },
                onScreenWindowList: { [self] in
                    routingWindowListRead?()
                    guard let frame = routingNativePopupFrame else { return [] }
                    return [[kCGWindowOwnerPID as String: 4242, kCGWindowNumber as String: 1_973_119,
                        kCGWindowLayer as String: LogicOnScreenWindows.popupMenuLevel,
                        kCGWindowBounds as String: frame.dictionaryRepresentation]]
                }, postPopupMenuEscape: { Issue.record("no Escape") },
                focusedApplicationPID: { [self] in frontPID })
            return logic
        }

        func configureOriginalPlateClick() throws {
            focusRestorationAckOnly = true
            let plate = builder.element(1_965_711)
            var position = CGPoint(x: 100, y: 300), size = CGSize(width: 100, height: 20)
            builder.setAttribute(plate, kAXPositionAttribute as String, try #require(AXValueCreate(.cgPoint, &position)))
            builder.setAttribute(plate, kAXSizeAttribute as String, try #require(AXValueCreate(.cgSize, &size)))
            builder.setAttributeSettable(plate, kAXValueAttribute as String, false)
            builder.setAttribute(plate, kAXWindowAttribute as String, window)
            routingFocusHit = { [self] app, point in
                guard CFEqual(app, self.app), point == CGPoint(x: 150, y: 310) else { return .success(nil) }
                routingFocusHitReads += 1
                if routingFocusHitReads == 1 {
                    if routingFocusClickFault == "plate" {
                        let replacement = builder.element(1_971_450)
                        builder.setRole(replacement, kAXTextFieldRole as String)
                        builder.setAttribute(replacement, kAXDescriptionAttribute as String, "Name")
                        builder.setAttribute(replacement, kAXValueAttribute as String, "Selected Canonical")
                        builder.setAttributeSettable(replacement, kAXValueAttribute as String, false)
                        builder.setChildren(replacement, [])
                        let children = builder.makeAXRuntime().children(strips[1]).map {
                            CFEqual($0, builder.element(1_965_711)) ? replacement : $0
                        }
                        builder.setChildren(strips[1], children)
                    } else if routingFocusClickFault == "frame" {
                        var changed = CGSize(width: 120, height: 20)
                        builder.setAttribute(builder.element(1_965_711), kAXSizeAttribute as String, AXValueCreate(.cgSize, &changed)!)
                    } else if routingFocusClickFault == "editor" {
                        builder.setAttributeSettable(builder.element(1_965_711), kAXValueAttribute as String, true)
                    } else if routingFocusClickFault == "source" {
                        builder.setChildren(mixer, [strips[0]])
                    } else if routingFocusClickFault == "peer" {
                        builder.setAttribute(builder.element(1_973_121), kAXValueAttribute as String, NSNumber(value: 0.4))
                    }
                }
                if routingFocusHitReads == 2 {
                    if routingFocusClickFault == "hit" { return .success(builder.element(1_971_451)) }
                    if routingFocusClickFault == "late_focus" {
                        builder.setAttribute(self.app, kAXFocusedUIElementAttribute as String, builder.element(1_971_451))
                    }
                    if routingFocusClickFault == "late_frame" {
                        var changed = CGSize(width: 120, height: 20)
                        builder.setAttribute(builder.element(1_965_711), kAXSizeAttribute as String, AXValueCreate(.cgSize, &changed)!)
                    }
                }
                return .success(builder.element(1_965_711))
            }
            routingFocusMouse = .init(postMouseEvent: { [self] type, point, count in
                guard point == CGPoint(x: 150, y: 310), count == 1,
                      type == .leftMouseDown || type == .leftMouseUp else {
                    Issue.record("Only the retained plate's single paired click is supported"); return false
                }
                routingFocusClickEvents.append(type)
                if type == .leftMouseUp {
                    if routingFocusClickFault == "release" { return false }
                    if routingFocusClickFault != "ack_only" {
                        builder.setAttribute(app, kAXFocusedUIElementAttribute as String, routingReplacement ?? strips[1])
                    }
                }
                return true
            }, postKeyEvent: { [self] key in key == 0x24 && (routingNameReturn?() ?? false) },
            postUnicodeScalar: { _ in Issue.record("No typing"); return false }, sleepMicros: { _ in })
        }

        func channel() -> AccessibilityChannel {
            if let routingLevelMouse {
                return AccessibilityChannel(runtime: .axBacked(isTrusted: { true },
                isLogicProRunning: { true }, hasVisibleWindow: { true }, logicRuntime: logic(),
                observationMouseRuntime: routingLevelMouse, canPostEvents: { true }))
            }
            return AccessibilityChannel(runtime: .axBacked(isTrusted: { true },
                isLogicProRunning: { true }, hasVisibleWindow: { true }, logicRuntime: logic(),
                trackRenameMouseRuntime: routingFocusMouse ?? .init(
                    postMouseEvent: { _, _, _ in Issue.record("No rename mouse fallback"); return false },
                    postKeyEvent: { [self] key in key == 0x24 && (routingNameReturn?() ?? false) },
                    postUnicodeScalar: { _ in Issue.record("No rename typing fallback"); return false }, sleepMicros: { _ in },
                    postFlaggedKeyEvent: { _, _ in Issue.record("No flagged rename key"); return false }),
                processRuntime: .init(logicProPID: { 4242 }, fallbackLogicProPID: { 4242 },
                    logicProRunning: { true }, activateLogicPro: { false }, logicIsFrontmost: { true },
                    logicProBundleURL: { nil }), canPostEvents: { true }))
        }
    }

    /// Metadata censuses must reach the route with a genuinely retained native pair,
    /// not manufacture the association missing from a bare Mixer resource.
    func modeMetadataCapture() async throws -> (cache: StateCache, registry: TargetRegistry, reference: String) {
        let f = try Fixture(), cache = StateCache(), registry = TargetRegistry()
        defer { f.removeBundle() }
        let body = try await inspect(f, cache: cache, registry: registry,
            domains: ["tracks", "strips", "associations"], scope: "selection")
        let id = try #require(body["snapshot_id"] as? String)
        let retained = try #require(await cache.retainedInspection(id: id))
        let capture = retained.capture
        let index = try #require(capture.channelStrips.firstIndex {
            $0.physicalBinding.map { CFEqual($0.strip, f.strips[1]) } == true
        })
        let reference = try #require(capture.mixerReference(at: index))
        let source = try #require(capture.channelStrips[index].physicalBinding)
        _ = try #require(await cache.retainedMixerAssociation(reference: reference, source: source,
            snapshot: await registry.currentSnapshot))
        return (cache, registry, reference.rawValue)
    }

    func inspect(_ f: Fixture, navigation: Bool = true, cache: StateCache = StateCache(),
                         fileReader: LogicProjectFileReader.Runtime = .unavailable,
                         registry: TargetRegistry = TargetRegistry(), projectRef: String? = nil,
                         domains: [String]? = ["associations"], guardedRenewalFocus: Bool = false,
                         guardedPassiveFocus: Bool = false,
                         scope: String = "whole_project") async throws -> [String: Any] {
        let gate = LogicMutationGate()
        let dependencies = HandlerDependencies(router: ChannelRouter(), cache: cache, targetRegistry: registry,
            poller: StatePoller(axChannel: f.channel(), cache: cache,
                runtime: .init(hasVisibleWindow: { true }, projectFileReader: fileReader,
                               keyboardFocus: {
                                   if f.guardedEntryHelpReads > 0, f.selections.isEmpty {
                                       f.globalFocusClassificationsDuringHeldEntry += 1
                                   }
                                   return guardedPassiveFocus || (guardedRenewalFocus && f.routingReplacement != nil)
                                       ? .textEditing(role: kAXLayoutItemRole as String, byInsertionPoint: true) : .notTextEditing
                               })),
            dialogPresent: { false }, supportBundleExporter: nil, mutationGate: gate,
            liveTrackNames: { [:] }, projectFileReader: fileReader, verifiedGate: VerifiedOpGate())
        let handler = try #require(OperationHandlerRegistry.handler(tool: "logic_project", command: "inspect_session"))
        var arguments: [String: Value] = ["allow_ui_navigation": .bool(navigation),
                                        "scope": .string(scope)]
        if let domains { arguments["domains"] = .array(domains.map(Value.string)) }
        if let projectRef { arguments["project_ref"] = .string(projectRef) }
        let params = arguments
        let result = await LogicProServer.runWithDeadline(tool: "logic_project", command: "inspect_session",
            commandParams: params, mutationGate: gate) { await handler(dependencies, params) }
        return try #require(sharedJSONObject(sharedToolText(result)))
    }

    @Test("A checked physical output intent keeps the actual opposite-ordinal association in its canonical task",
          arguments: ["forward", "cancel", "late_peer", "unread_scalar", "unread_range", "boolean_scalar", "stereo", "no_op", "ack_only", "newer", "retired", "late_project", "absent_pan", "occupied_peer", "late_peer_send", "known_plugin", "unread_plugin", "unread_plugin_bypass", "post_write_loss", "unassigned_physical", "unoffered_physical", "census_redraw", "census_foreign", "census_scalar", "census_input", "census_send", "census_plugin", "census_header", "census_project", "coupled", "coupled_cancel", "coupled_second_failure", "coupled_newer_name", "coupled_late_peer", "coupled_project", "coupled_retired", "coupled_same", "coupled_name_leaf_peer", "coupled_editor", "coupled_foreign_editor", "coupled_retired_editor"])
    func canonicalPhysicalOutputUsesTheCapturedPair(mode: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: mode)
    }

    @Test("Final physical-output popup custody loss is a terminal automatic-cleanup refusal")
    func finalPhysicalOutputPopupCustodyLossIsTerminal() async throws {
        try await assertCanonicalPhysicalOutput(mode: "terminal_late_project")
    }

    @Test("An existing checked Bus output may depart only through a singleton local output goal",
          arguments: ["physical", "stereo", "physical_input", "misleading_input", "mixed_name", "mixed_input", "no_output", "no_receiver", "own_bus_input"])
    func canonicalBusDeparturePreviewRetainsItsNarrowContract(destination: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_" + destination)
    }

    @Test("An observed existing Bus destination retains only its singleton supported output goal",
          arguments: ["arrival", "arrival_physical_before", "arrival_physical_input", "arrival_no_receiver", "arrival_own_bus_input", "arrival_misleading_input", "arrival_mixed_name", "arrival_mixed_input", "arrival_bus_before"])
    func canonicalObservedExistingBusPreview(_ profile: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_" + profile)
    }

    @Test("A checked Bus replacement retains both distinct existing receiver prerequisites",
          arguments: ["replacement", "replacement_no_before_receiver", "replacement_no_after_receiver",
                      "replacement_mixed_name", "replacement_mixed_input"])
    func canonicalExistingBusReplacementPreview(_ profile: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_arrival_" + profile)
    }

    @Test("Existing-Bus replacement checks both receivers before writing and verifies its owned inverse",
          arguments: ["forward", "physical_input", "physical_cancel", "misleading_before", "misleading_after",
                      "cancel", "late_peer", "late_project", "popup_both_retired"])
    func canonicalExistingBusReplacementExecution(_ outcome: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_" + outcome)
    }

    @Test("A post-write input Cancel must recover retained offscreen observations before final verification")
    func canonicalBusReplacementRecoversOffscreenReadback() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_offscreen_peer")
    }

    @Test("A retained Bus output inverse recovers a peer hidden by its preceding prerequisite read")
    func canonicalBusReplacementRechecksAnOffscreenPeerBeforeItsInverse() async throws {
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_replacement_offscreen_peer",
            lateUnreadablePeerRouting: true
        )
    }

    @Test("Scroll To recovery cannot reuse a checked output sampled before its navigation")
    func canonicalBusRecoveryRenewsTheCheckedOutput() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_offscreen_peer_checked_change")
    }

    @Test("Recovery restores the first viewport, not a later owned input-menu displacement")
    func canonicalBusRecoveryRetainsItsFirstViewport() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_offscreen_peer_intermediate_viewport")
    }

    @Test("Positive output-slot absence cannot authorize Scroll To recovery")
    func canonicalBusRecoveryRejectsOutputNoSlot() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_offscreen_peer_output_no_slot")
    }

    @Test("Positive input-slot absence cannot authorize Scroll To recovery")
    func canonicalBusRecoveryRejectsInputNoSlot() async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_replacement_offscreen_peer_input_no_slot")
    }

    @Test("Original-header renewal restores its observed Mixer position before retaining an input source",
          arguments: ["owned", "stable_frames", "stable_recovery_frames", "ack_only", "unread_geometry", "foreign_bar", "vertical_bar",
                      "foreign_geometry_window", "foreign_geometry_mixer", "foreign_geometry_document", "foreign_geometry_headers", "foreign_geometry_count"])
    func originalHeaderRenewalRestoresItsObservedMixerViewport(profile: String) async throws {
        final class Probe: @unchecked Sendable { var leaves = 0; var writes = 0; var injected = false }
        let f = try Fixture(), b = f.builder, gate = LogicMutationGate(), probe = Probe()
        defer { f.removeBundle() }
        let owner = b.element(1_291_900), controls = b.element(1_291_901), toolbar = b.element(1_291_902)
        let view = b.element(1_291_903), root = b.element(1_291_904), scroll = b.element(1_291_905)
        let submenu = b.element(1_291_906), output = b.element(1_291_907), audio = b.element(1_291_908)
        let horizontal = b.element(1_291_909), thumb = b.element(1_291_910), replacement = b.element(1_291_911)
        for node in [owner, controls, toolbar] { b.setRole(node, kAXGroupRole as String) }
        b.setFrame(f.window, x: 0, y: 30, width: 1000, height: 800)
        b.setFrame(owner, x: 0, y: 300, width: 1000, height: 530)
        b.setFrame(f.mixer, x: 0, y: 300, width: 2000, height: 600)
        b.setChildren(toolbar, [view]); b.setChildren(controls, [toolbar]); b.setChildren(owner, [f.mixer, controls])
        b.setChildren(f.window, [f.rail, owner, b.element(1_965_720)])
        for (node, role, title) in [(view, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical),
            (root, kAXMenuRole, ""), (scroll, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical),
            (submenu, kAXMenuRole, ""), (output, kAXMenuItemRole, AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
            (audio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical)] {
            b.setRole(node, role as String); b.setAttribute(node, kAXTitleAttribute as String, title)
            b.setAttribute(node, kAXEnabledAttribute as String, true); b.setAttribute(node, kAXWindowAttribute as String, f.window)
            b.setActionNames(node, [kAXPressAction as String, kAXCancelAction as String])
        }
        b.setChildren(output, []); b.setChildren(audio, []); b.setChildren(submenu, [output, audio])
        b.setChildren(scroll, [submenu]); b.setChildren(root, [scroll]); b.setChildren(view, [])
        b.setRole(horizontal, kAXScrollBarRole as String)
        b.setAttribute(horizontal, kAXOrientationAttribute as String, kAXHorizontalOrientationValue as String)
        b.setAttribute(horizontal, kAXWindowAttribute as String, f.window); b.setAttribute(horizontal, kAXParentAttribute as String, owner)
        b.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.25))
        b.setAttributeSettable(horizontal, kAXValueAttribute as String, true)
        b.setFrame(horizontal, x: 0, y: 813, width: 1000, height: 17)
        b.setRole(thumb, kAXValueIndicatorRole as String); b.setAttribute(thumb, kAXWindowAttribute as String, f.window)
        b.setFrame(thumb, x: 75, y: 814, width: 700, height: 15); b.setChildren(horizontal, [thumb]); b.setChildren(thumb, [])
        f.routingFocusHit = { _, _ in .success(thumb) }
        f.routingRead = { element, attribute in
            if profile == "unread_geometry", f.selections.count >= 4,
               CFEqual(element, replacement), attribute == kAXPositionAttribute as String {
                probe.injected = true
                b.removeAttribute(replacement, attribute)
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, horizontal), attribute == kAXValueAttribute as String {
                return .success(b.attributeValue(horizontal, attribute) as? NSNumber)
            }
            return nil
        }
        for (index, strip) in f.strips.enumerated() { b.setFrame(strip, x: CGFloat(index) * 100 - 55, y: 350, width: 100, height: 300) }
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let before = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let pairs = await before.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let original = try #require(pairs.first { CFEqual($0.track.header, f.headers[0]) })
            #expect(before.effects.restoration == "restored")
            let sampledGeometry = try #require(before.observedMixerViewportGeometry())
            let suppliedGeometry: AccessibilityChannel.HeldSelectionAssociation.MixerViewportGeometry? = profile.hasPrefix("foreign_geometry_")
                ? .init(window: profile == "foreign_geometry_window" ? b.element(1_291_912) : sampledGeometry.window,
                    mixer: profile == "foreign_geometry_mixer" ? b.element(1_291_912) : sampledGeometry.mixer,
                    headers: profile == "foreign_geometry_headers" ? Array(sampledGeometry.headers.reversed()) : sampledGeometry.headers,
                    document: profile == "foreign_geometry_document" ? "file:///foreign.logicx" : sampledGeometry.document,
                    frames: profile == "foreign_geometry_count" ? Array(sampledGeometry.frames.dropLast()) : sampledGeometry.frames,
                    horizontal: sampledGeometry.horizontal, vertical: sampledGeometry.vertical) : nil
            b.setRole(replacement, kAXLayoutItemRole as String)
            b.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
            b.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
            b.setChildren(replacement, b.makeAXRuntime().children(f.strips[1]))
            b.setFrame(replacement, x: 45, y: 350, width: 100, height: 300)
            f.routingReplacement = replacement; b.setChildren(f.mixer, [f.strips[0], replacement])
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, replacement)
            f.routingSelection = { _ in
                b.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.75))
                if profile == "foreign_bar" { b.setAttribute(horizontal, kAXParentAttribute as String, controls) }
                if profile == "vertical_bar" { b.setAttribute(horizontal, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String) }
                if profile != "stable_frames" {
                    for (index, strip) in [f.strips[0], replacement].enumerated() {
                        b.setFrame(strip, x: CGFloat(index) * 100 - 255, y: 350, width: 100, height: 300)
                    }
                }
            }
            f.routingSetter = { element, attribute, value in
                guard CFEqual(element, horizontal), attribute == kAXValueAttribute as String,
                      let number = value as? NSNumber else { return nil }
                probe.writes += 1
                if profile != "ack_only" {
                    b.setAttribute(horizontal, attribute, number)
                    for (index, strip) in [f.strips[0], replacement].enumerated() {
                        b.setFrame(strip, x: CGFloat(index) * 100 - 55, y: 350, width: 100, height: 300)
                    }
                }
                return true
            }
            f.routingChildrenResult = { element in
                guard profile == "owned", CFEqual(element, view), !probe.injected,
                      !b.makeAXRuntime().children(view).isEmpty else { return nil }
                probe.injected = true
                Thread.sleep(forTimeInterval: 1.55) // The first empty menu read outlasts the open wait.
                return .success([])
            }
            f.routingAction = { element, action in
                if CFEqual(element, view), action == kAXPressAction as String { b.setChildren(view, [root]); return true }
                if CFEqual(element, root), action == kAXCancelAction as String { b.setChildren(view, []); return true }
                if (CFEqual(element, output) || CFEqual(element, audio)), action == kAXPressAction as String {
                    probe.leaves += 1
                    let offset: CGFloat = CFEqual(element, audio) ? (profile == "stable_recovery_frames" ? -55 : 0) : -600
                    b.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: CFEqual(element, audio) ? 0 : 1))
                    for (index, strip) in [f.strips[0], replacement].enumerated() {
                        b.setFrame(strip, x: CGFloat(index) * 100 + offset, y: 350, width: 100, height: 300)
                    }
                    b.setChildren(view, []); return true
                }
                Issue.record("Only the existing owned Scroll To and native viewport inverse are allowed"); return false
            }
            let renewed = await AccessibilityChannel.renewSourceThroughOriginalHeader(original,
                original: original.strip, runtime: runtime, restoringMixerGeometry: suppliedGeometry)
            if profile.hasPrefix("foreign_geometry_") {
                #expect(f.selections.count == 2, "Foreign geometry must refuse before any renewal selection")
            }
            let positive = ["owned", "stable_frames", "stable_recovery_frames"].contains(profile)
            if profile == "owned" { #expect(probe.injected) }
            if positive || profile == "ack_only" { #expect(probe.leaves == 2 && probe.writes == 1) }
            else { #expect(probe.writes == 0) }
            if profile == "unread_geometry" { #expect(probe.injected, "Reach the actual deciding native geometry read") }
            if !positive {
                #expect(renewed.source == nil)
                #expect(renewed.effects.restoration != "restored")
            } else {
                let renewedSource = try #require(renewed.source)
                #expect(renewedSource.pair.track.matches(original.track))
                #expect(renewed.effects.restoration == "restored")
                #expect((b.attributeValue(horizontal, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.25)
                #expect(AXHelpers.getPosition(replacement, runtime: runtime.ax)?.x == 45)
            }
        }
    }

    @Test("Explicitly scoped native Mixer Scroll To preserves its original physical viewport",
          .enabled(if: ProcessInfo.processInfo.environment["LOGIC_MCP_NATIVE_MIXER_RECOVERY_PROJECT"] != nil))
    func nativeMixerScrollToRetainsItsObservedOwners() async throws {
        let expectedPath = try #require(ProcessInfo.processInfo.environment["LOGIC_MCP_NATIVE_MIXER_RECOVERY_PROJECT"])
        try #require(!expectedPath.isEmpty && AXIsProcessTrusted(), "Native AX permission and an explicit project are required")
        let runtime = AXLogicProElements.Runtime.production
        let app = try #require(AXLogicProElements.appRoot(runtime: runtime))
        let window: AXUIElement = try #require(AXHelpers.getAttribute(app, kAXMainWindowAttribute as String, runtime: runtime.ax))
        let observedDocument = try #require(AXHelpers.getAttribute(window, kAXDocumentAttribute as String, runtime: runtime.ax) as String?)
        let observedURL = try #require(URL(string: observedDocument))
        try #require(observedURL.isFileURL && observedURL.standardizedFileURL.path == URL(fileURLWithPath: expectedPath).standardizedFileURL.path,
                     "Refuse a different project before any navigation")
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "native-owned-mixer-scroll"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
            deadline: ContinuousClock.now.advanced(by: .seconds(45)))
        try await OperationTraceContext.$current.withValue(context) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let geometry = try #require(held.observedMixerViewportGeometry())
            let recovered = await held.recoverMixerReadability(restoring: geometry,
                referenceIsCurrent: { true }, stoppingWhen: { !gate.stillOwns(claim) })
            #expect(recovered)
            #expect(held.effects.restoration == "restored")
            #expect(Array(held.effects.changed.prefix(2)) == ["mixer_scroll_to_output", "mixer_scroll_to_audio"])
            #expect(held.effects.changed.dropFirst(2).allSatisfy({
                ["mixer_horizontal_viewport", "mixer_vertical_viewport"].contains($0)
            }))
            #expect(held.observedMixerViewportGeometry()?.frames == geometry.frames)
            #expect(held.permitsRead())
        }
    }

    final class MixerViewportRecoveryProbe: @unchecked Sendable {
        var viewParentReads = 0
        var viewChildrenReads = 0
        var firstOpenParentRead: Int?
        var firstLeafChildrenRead: Int?
        var injected = false
        var foreignActions = 0
        var cancels = 0
        var leafPresses = 0
        var outputValueReads = 0
        var viewportWrites = 0
        var initialSelectionMoved = false
        var initialReferenceCalls = 0
        var initialStopCalls = 0
        var initialStopsAtWrite: Int?
        var referenceCurrent = true
        var referencesAfterInverse = 0
        var stopsAfterInverse = 0
        var rootAvailableAt: ContinuousClock.Instant?
    }

    typealias MixerViewportRecoveryNodes = (
        view: AXUIElement,
        root: AXUIElement,
        output: AXUIElement,
        audio: AXUIElement,
        controls: AXUIElement,
        toolbar: AXUIElement,
        foreignControls: AXUIElement,
        competingRoot: AXUIElement,
        horizontal: AXUIElement,
        thumb: AXUIElement,
        otherAxis: AXUIElement
    )

    static func runMixerViewportRecovery(_ fault: String, parentFault: Int? = nil, childrenFault: Int? = nil, failedOpen: Bool = false,
             stopFault: Int? = nil, publicationReferenceFault: Int? = nil,
             publicationStopFault: Int? = nil) async throws -> MixerViewportRecoveryProbe {
        let f = try Fixture(), gate = LogicMutationGate(), probe = MixerViewportRecoveryProbe()
        defer { f.removeBundle() }
        for (index, strip) in f.strips.enumerated() {
            f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 100, width: 100, height: 300)
        }
        let view = f.builder.element(1_975_500), root = f.builder.element(1_975_501)
        let scroll = f.builder.element(1_975_502), submenu = f.builder.element(1_975_503)
        let output = f.builder.element(1_975_504), audio = f.builder.element(1_975_505)
        let controls = f.builder.element(1_975_506), toolbar = f.builder.element(1_975_507)
        let foreignControls = f.builder.element(1_975_508), competingRoot = f.builder.element(1_975_509)
        f.builder.setRole(controls, kAXGroupRole as String); f.builder.setRole(toolbar, kAXGroupRole as String)
        f.builder.setRole(foreignControls, kAXGroupRole as String); f.builder.setChildren(foreignControls, [])
        f.builder.setRole(competingRoot, kAXMenuRole as String); f.builder.setChildren(competingRoot, [])
        for (element, role, title) in [
            (view, kAXMenuButtonRole, AXLocalePolicy.viewMenuBar.canonical),
            (root, kAXMenuRole, ""),
            (scroll, kAXMenuItemRole, AXLocalePolicy.mixerScrollToMenuItem.canonical),
            (submenu, kAXMenuRole, ""),
            (output, kAXMenuItemRole, fault == "native_english_outputs" ? "Outputs"
                : fault == "native_korean_outputs" ? "출력"
                : fault == "native_japanese_outputs" ? "出力"
                : fault == "singular_filter_output" ? "Output" : AXLocalePolicy.mixerScrollToOutputsMenuItem.canonical),
            (audio, kAXMenuItemRole, AXLocalePolicy.mixerTypeFilterAudio.canonical)
        ] {
            f.builder.setRole(element, role as String)
            f.builder.setAttribute(element, kAXTitleAttribute as String, title)
            f.builder.setAttribute(element, kAXEnabledAttribute as String, true)
            f.builder.setAttribute(element, kAXWindowAttribute as String, f.window)
            f.builder.setActionNames(element, [kAXPressAction as String, kAXCancelAction as String])
        }
        f.builder.setChildren(output, []); f.builder.setChildren(audio, [])
        f.builder.setChildren(submenu, [output, audio]); f.builder.setChildren(scroll, [submenu])
        f.builder.setChildren(root, [scroll]); f.builder.setChildren(view, [])
        f.builder.setChildren(toolbar, [view]); f.builder.setChildren(controls, [toolbar])
        f.builder.setChildren(f.window, f.builder.makeAXRuntime().children(f.window) + [controls, foreignControls])
        let transient = fault.contains("_transient")
        let nativeHorizontal = fault.hasPrefix("native_hidden_horizontal")
        let nativeVertical = fault.hasPrefix("native_hidden_vertical")
        let nativeViewport = nativeHorizontal || nativeVertical
        let horizontal = f.builder.element(1_975_510), thumb = f.builder.element(1_975_511)
        let mixedViewport = fault.contains("_mixed")
        let otherAxis = f.builder.element(1_975_513), otherThumb = f.builder.element(1_975_514)
        if nativeViewport {
            let owner = f.builder.element(1_975_512)
            f.builder.setRole(owner, kAXGroupRole as String)
            f.builder.setFrame(f.window, x: 0, y: 30, width: 1000, height: 800)
            f.builder.setFrame(owner, x: 0, y: 300, width: 1000, height: 530)
            // A bar that is always shown stands in a gutter below the strips (13.0.1).
            f.builder.setFrame(f.mixer, x: 0, y: 300, width: 2000, height: fault.hasSuffix("_gutter") ? 514 : 600)
            f.builder.setChildren(owner, [f.mixer, controls])
            f.builder.setChildren(f.window, [f.rail, owner, f.builder.element(1_965_720)])
            f.builder.setRole(horizontal, kAXScrollBarRole as String)
            f.builder.setAttribute(horizontal, kAXOrientationAttribute as String,
                nativeVertical || fault.hasSuffix("_vertical")
                    ? kAXVerticalOrientationValue as String : kAXHorizontalOrientationValue as String)
            f.builder.setAttribute(horizontal, kAXWindowAttribute as String, f.window)
            f.builder.setAttribute(horizontal, kAXParentAttribute as String, fault.hasSuffix("_foreign") ? foreignControls : owner)
            f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.25))
            f.builder.setAttributeSettable(horizontal, kAXValueAttribute as String, true)
            f.builder.setFrame(horizontal, x: nativeVertical ? 983 : 0, y: nativeVertical ? 300 : 813,
                width: nativeVertical ? 17 : 1000, height: nativeVertical ? 530 : 17)
            f.builder.setRole(thumb, kAXValueIndicatorRole as String)
            f.builder.setAttribute(thumb, kAXWindowAttribute as String, f.window)
            f.builder.setFrame(thumb, x: nativeVertical ? 984 : 75, y: nativeVertical ? 350 : 814,
                width: nativeVertical ? 15 : 700, height: nativeVertical ? 400 : 15)
            f.builder.setChildren(horizontal, [thumb]); f.builder.setChildren(thumb, [])
            // Like the observed native bar, its owner omits it from AXChildren.
            if fault.contains("_exposed") {
                f.builder.setChildren(owner, [f.mixer, controls, horizontal])
            }
            if mixedViewport {
                f.builder.setRole(otherAxis, kAXScrollBarRole as String)
                f.builder.setAttribute(otherAxis, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
                f.builder.setAttribute(otherAxis, kAXWindowAttribute as String, f.window)
                f.builder.setAttribute(otherAxis, kAXParentAttribute as String, owner)
                f.builder.setAttribute(otherAxis, kAXValueAttribute as String, NSNumber(value: 0.25))
                f.builder.setAttributeSettable(otherAxis, kAXValueAttribute as String, true)
                f.builder.setFrame(otherAxis, x: 983, y: 300, width: 17, height: 530)
                f.builder.setRole(otherThumb, kAXValueIndicatorRole as String)
                f.builder.setAttribute(otherThumb, kAXWindowAttribute as String, f.window)
                f.builder.setFrame(otherThumb, x: 984, y: 350, width: 15, height: 400)
                f.builder.setChildren(otherAxis, [otherThumb]); f.builder.setChildren(otherThumb, [])
            }
            f.routingFocusHit = { _, point in
                // Its thumb is a button there; only its edge reads as the bar.
                if fault.hasSuffix("_gutter") {
                    return .success(point.y < 813 ? f.mixer : point.y < 817 ? horizontal : controls)
                }
                if probe.leafPresses == 1 && fault.contains("_estimate") { return .success(nil) }
                if probe.viewportWrites == 1 && fault.hasSuffix("_estimate_fade") {
                    probe.injected = true
                    return .success(nil)
                }
                if transient && (probe.leafPresses == 0 || fault.hasSuffix("_gone") && probe.injected) {
                    return .success(nil)
                }
                return .success(mixedViewport && point.y < 800 ? otherThumb : thumb)
            }
            for (index, strip) in f.strips.enumerated() {
                f.builder.setFrame(strip, x: CGFloat(index) * 100 - (nativeVertical ? 0 : 55),
                    y: nativeVertical || mixedViewport ? 337 : 350, width: 100, height: 300)
            }
            f.routingSetter = { element, attribute, value in
                guard (CFEqual(element, horizontal) || mixedViewport && CFEqual(element, otherAxis)),
                      attribute == kAXValueAttribute as String,
                      let number = value as? NSNumber else { return nil }
                probe.viewportWrites += 1
                if f.builder.attributeValue(f.window, kAXDocumentAttribute as String) as? String == "file:///tmp/Foreign.logicx" {
                    probe.foreignActions += 1
                }
                if fault.hasSuffix("_ack_only") { return true }
                if transient {
                    let stored = number.floatValue
                    f.builder.setAttribute(element, attribute, NSNumber(value: stored))
                    let travel = fault.hasSuffix("_short") ? 80.0 : 144 / 0.656
                    let span = fault.hasSuffix("_estimate_exact") ? 144.0 : travel
                    let miss = fault.hasSuffix("_estimate_miss") && probe.viewportWrites == 2
                    let offset = (Double(stored) * span).rounded() + (miss ? 1 : 0)
                    for (index, strip) in f.strips.enumerated() {
                        let error: CGFloat = fault.hasSuffix("_off_one") && index == 1 ? 1 : 0
                        f.builder.setFrame(strip, x: CGFloat(index) * 100 - CGFloat(offset) + error,
                            y: 350, width: 100, height: 300)
                    }
                    return true
                }
                f.builder.setAttribute(element, attribute, number)
                if fault.hasSuffix("_mixed_late_peer"), probe.viewportWrites == 1 {
                    probe.injected = true
                    f.builder.setAttribute(otherAxis, kAXValueAttribute as String, NSNumber(value: 0.5))
                }
                f.builder.setFrame(thumb, x: nativeVertical ? 984 : 75, y: nativeVertical ? 350 : 814,
                    width: nativeVertical ? 15 : 700, height: nativeVertical ? 400 : 15)
                for (index, strip) in f.strips.enumerated() {
                    let x = mixedViewport
                        ? ((f.builder.attributeValue(horizontal, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.25 ? 55 : 0)
                        : (nativeVertical ? 0 : 55)
                    let otherValue = (f.builder.attributeValue(otherAxis, kAXValueAttribute as String) as? NSNumber)?.doubleValue
                    let y = mixedViewport ? (otherValue == 0.25 ? 337 : otherValue == 0.5 ? 324 : 350)
                        : (nativeVertical ? 337 : 350)
                    f.builder.setFrame(strip, x: CGFloat(index) * 100 - CGFloat(x),
                        y: CGFloat(y), width: 100, height: 300)
                }
                return true
            }
        }
        let claim = try #require(gate.tryAcquire(operation: "scroll-to-readback"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) { @Sendable in
            try await Self.exerciseMixerViewportRecovery(fault, fixture: f, probe: probe,
                nodes: (view, root, output, audio, controls, toolbar, foreignControls,
                    competingRoot, horizontal, thumb, otherAxis),
                nativeViewport: nativeViewport, nativeVertical: nativeVertical, mixedViewport: mixedViewport,
                parentFault: parentFault, childrenFault: childrenFault, failedOpen: failedOpen,
                stopFault: stopFault, publicationReferenceFault: publicationReferenceFault,
                publicationStopFault: publicationStopFault)
        }
        return probe
    }

    static func exerciseMixerViewportRecovery(
        _ fault: String, fixture f: Fixture, probe: MixerViewportRecoveryProbe,
        nodes: MixerViewportRecoveryNodes, nativeViewport: Bool, nativeVertical: Bool, mixedViewport: Bool,
        parentFault: Int?, childrenFault: Int?, failedOpen: Bool, stopFault: Int?,
        publicationReferenceFault: Int?, publicationStopFault: Int?
    ) async throws {
        let (view, root, output, audio, controls, toolbar, foreignControls,
            competingRoot, horizontal, thumb, otherAxis) = nodes
        let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
            logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
        // A selection in a short Mixer does not look at that bar: only the reading of the whole Mixer does.
        if fault.hasSuffix("_gutter") { #expect(try #require(held.observedMixerViewportGeometry()).horizontal == nil) }
        let geometry = try #require(fault.hasSuffix("_gutter") ? held.wholeMixerGeometry() : held.observedMixerViewportGeometry())
        if fault.hasSuffix("_gutter") { #expect(geometry.horizontal != nil) }
        f.routingReadResult = { element, attribute in
            if nativeViewport, (CFEqual(element, horizontal) || mixedViewport && CFEqual(element, otherAxis)),
               attribute == kAXValueAttribute as String {
                if probe.leafPresses == 1, fault.hasSuffix("_early") {
                    probe.outputValueReads += 1
                    if probe.outputValueReads > 2 { return .success(nil) }
                }
                if probe.leafPresses == 2, fault.hasSuffix("_late_document") {
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    probe.injected = true
                }
                if probe.leafPresses == 2, fault.hasSuffix("_boolean") { return .success(NSNumber(value: false)) }
                // Preserve native numeric zero; the generic fixture's
                // convenience bridge otherwise coerces NSNumber(0) to Bool.
                return .success(f.builder.attributeValue(element, attribute) as? NSNumber)
            }
            if fault == "unread_parent", CFEqual(element, root), attribute == kAXParentAttribute as String {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        }
        f.routingRead = { element, attribute in
            if fault == "output_end_late", probe.leafPresses == 1, !probe.injected,
               CFEqual(element, f.strips[0]), attribute == kAXSizeAttribute as String {
                // The first position read was still stale. The next census sees the redraw.
                probe.injected = true
                f.builder.setFrame(element, x: 0, y: 100, width: 100, height: 300)
            }
            if CFEqual(element, view), attribute == kAXParentAttribute as String {
                probe.viewParentReads += 1
                if probe.viewParentReads == parentFault {
                    probe.injected = true
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
            }
        }
        f.routingChildrenRead = { element in
            if CFEqual(element, view) {
                if let ready = probe.rootAvailableAt, ContinuousClock.now >= ready {
                    probe.rootAvailableAt = nil
                    f.builder.setChildren(view, [root])
                }
                probe.viewChildrenReads += 1
                if probe.viewChildrenReads == childrenFault {
                    probe.injected = true
                    if fault == "late_competing_root" {
                        f.builder.setChildren(view, [root, competingRoot])
                    } else {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                }
            }
        }
        f.routingAction = { element, action in
            if f.builder.attributeValue(f.window, kAXDocumentAttribute as String) as? String == "file:///tmp/Foreign.logicx" {
                probe.foreignActions += 1
            }
            if CFEqual(element, view), action == kAXPressAction as String {
                if probe.firstOpenParentRead == nil { probe.firstOpenParentRead = probe.viewParentReads }
                if fault == "delayed_root" {
                    probe.rootAvailableAt = ContinuousClock.now.advanced(by: .milliseconds(160))
                    f.builder.setChildren(view, []); return true
                }
                f.builder.setChildren(view, [root])
                if fault == "native_container_parent" { f.builder.setAttribute(root, kAXParentAttribute as String, controls) }
                if fault == "foreign_container_parent" { f.builder.setAttribute(root, kAXParentAttribute as String, foreignControls) }
                if fault == "wrong_depth_parent" { f.builder.setAttribute(root, kAXParentAttribute as String, toolbar) }
                if fault == "missing_parent" { f.builder.removeAttribute(root, kAXParentAttribute as String) }
                return !failedOpen
            }
            if CFEqual(element, root), action == kAXCancelAction as String {
                probe.cancels += 1; f.builder.setChildren(view, []); return true
            }
            if CFEqual(element, output) || CFEqual(element, audio), action == kAXPressAction as String {
                probe.leafPresses += 1
                if fault.hasPrefix("output_end") {
                    for (index, strip) in f.strips.enumerated() {
                        let late = fault == "output_end_late" && index == 0
                        let shift: CGFloat = CFEqual(element, output) ? (late ? 400 : 0) : 800
                        f.builder.setFrame(strip, x: CGFloat(index) * 100 + shift, y: 100, width: 100, height: 300)
                    }
                }
                if probe.firstLeafChildrenRead == nil { probe.firstLeafChildrenRead = probe.viewChildrenReads }
                if fault.contains("_transient"), CFEqual(element, output) {
                    let short = fault.hasSuffix("_short")
                    f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: short ? 1.0 : 0.656))
                    for (index, strip) in f.strips.enumerated() {
                        f.builder.setFrame(strip, x: CGFloat(index) * 100 - (short ? 80 : 144), y: 350, width: 100, height: 300)
                    }
                }
                if nativeViewport, CFEqual(element, audio) {
                    f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0))
                    if mixedViewport { f.builder.setAttribute(otherAxis, kAXValueAttribute as String, NSNumber(value: 0)) }
                    f.builder.setFrame(thumb, x: nativeVertical ? 984 : 0, y: nativeVertical ? 300 : 814,
                        width: nativeVertical ? 15 : 700, height: nativeVertical ? 400 : 15)
                    for (index, strip) in f.strips.enumerated() {
                        f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 350, width: 100, height: 300)
                    }
                }
                f.builder.setChildren(view, []); return true
            }
            return false
        }
        let referenceIsCurrent: @Sendable () async -> Bool = {
            if probe.viewportWrites > 0 {
                probe.referencesAfterInverse += 1
                if probe.referencesAfterInverse == publicationReferenceFault {
                    probe.injected = true
                    f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.5))
                    for (index, strip) in f.strips.enumerated() {
                        f.builder.setFrame(strip, x: CGFloat(index) * 100 - 110, y: 350, width: 100, height: 300)
                    }
                }
            }
            if fault.hasSuffix("_before_selection"), f.selections.isEmpty {
                probe.initialReferenceCalls += 1
                if probe.initialReferenceCalls == 2 {
                    probe.injected = true
                    f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.5))
                    for (index, strip) in f.strips.enumerated() {
                        f.builder.setFrame(strip, x: CGFloat(index) * 100 - 110, y: 350, width: 100, height: 300)
                    }
                }
            }
            if probe.viewportWrites == 1, fault.hasSuffix("_estimate_other_file") {
                probe.injected = true
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            }
            if probe.leafPresses == 2, fault.hasSuffix("_transient_gone") { probe.injected = true }
            if probe.leafPresses == 2, fault.contains("_late_reference_"), !probe.injected {
                probe.injected = true
                if fault.hasSuffix("_project") {
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                } else if fault.hasSuffix("_control") {
                    f.builder.setAttribute(horizontal, kAXParentAttribute as String, foreignControls)
                } else {
                    f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.5))
                }
            }
            return probe.referenceCurrent
        }
        if fault.hasPrefix("output_end") {
            for (index, strip) in f.strips.enumerated() {
                f.builder.setFrame(strip, x: CGFloat(index) * 100 + 400, y: 100, width: 100, height: 300)
            }
        }
        let recovered: Bool
        if fault.contains("_initial_observation") {
            // Native selection can move an omitted Mixer scrollbar
            // before any later original-header renewal takes a sample.
            f.routingSelection = { _ in
                if probe.initialStopsAtWrite == nil { probe.initialStopsAtWrite = probe.initialStopCalls }
                guard !probe.initialSelectionMoved else { return }
                probe.initialSelectionMoved = true
                f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0))
                if mixedViewport { f.builder.setAttribute(otherAxis, kAXValueAttribute as String, NSNumber(value: 0)) }
                for (index, strip) in f.strips.enumerated() {
                    f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 350, width: 100, height: 300)
                }
            }
            let pairs = await held.observe(referenceIsCurrent: referenceIsCurrent,
                stoppingWhen: {
                    probe.initialStopCalls += 1
                    if probe.viewportWrites > 0 {
                        probe.stopsAfterInverse += 1
                        if probe.stopsAfterInverse == publicationStopFault {
                            probe.injected = true
                            f.builder.setAttribute(horizontal, kAXValueAttribute as String, NSNumber(value: 0.5))
                            for (index, strip) in f.strips.enumerated() {
                                f.builder.setFrame(strip, x: CGFloat(index) * 100 - 110, y: 350, width: 100, height: 300)
                            }
                        }
                    }
                    if f.selections.isEmpty, probe.initialStopCalls == stopFault {
                        probe.injected = true
                        probe.referenceCurrent = false
                    }
                    return false
                }, allHeldHeaders: true)
            if fault.hasSuffix("_mixed_late_peer") {
                #expect(probe.injected && pairs.isEmpty && probe.viewportWrites == 1 && probe.leafPresses == 0)
                #expect((f.builder.attributeValue(otherAxis, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.5)
            } else if publicationReferenceFault != nil || publicationStopFault != nil {
                #expect(probe.injected && probe.initialSelectionMoved && f.selections == [1, 0])
                #expect(pairs.isEmpty && probe.viewportWrites == 1 && probe.leafPresses == 2)
                #expect((f.builder.attributeValue(horizontal, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.5)
            } else if stopFault != nil {
                #expect(probe.injected && !probe.initialSelectionMoved && f.selections.isEmpty)
                #expect(pairs.isEmpty && probe.viewportWrites == 0 && probe.leafPresses == 0)
            } else if fault.hasSuffix("_before_selection") {
                #expect(probe.injected && !probe.initialSelectionMoved && f.selections.isEmpty)
                #expect(pairs.isEmpty && probe.viewportWrites == 0 && probe.leafPresses == 0)
                #expect((f.builder.attributeValue(horizontal, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.5)
            } else {
                #expect(probe.initialSelectionMoved && f.selections == [1, 0])
                #expect(pairs.count == (fault.contains("_late_reference_") ? 0 : 2))
            }
            recovered = held.effects.restoration == "restored"
        } else {
            let routeRead = fault.contains("_route_")
            recovered = await held.recoverMixerReadability(restoring: geometry,
                drawingAll: routeRead, allowHorizontalMove: routeRead,
                referenceIsCurrent: referenceIsCurrent, stoppingWhen: {
                    fault.hasSuffix("_route_transient_stop") && probe.leafPresses == 2
                })
        }
        if parentFault != nil || childrenFault != nil {
            #expect(probe.injected, "Reach the actual last deciding native path/menu read")
            #expect(probe.foreignActions == 0, "No opening, leaf or cleanup action in a foreign document")
            #expect(!recovered)
            if fault == "late_competing_root" { #expect(probe.leafPresses == 0) }
        } else if ["foreign_container_parent", "wrong_depth_parent", "missing_parent", "unread_parent", "singular_filter_output"].contains(fault) {
            #expect(!recovered)
            #expect(probe.leafPresses == 0)
        } else if failedOpen {
            #expect(!recovered)
            #expect(probe.cancels == 1)
            #expect(f.builder.makeAXRuntime().children(view).isEmpty)
        } else if publicationReferenceFault != nil || publicationStopFault != nil || fault.hasSuffix("_mixed_late_peer") {
            #expect(!recovered)
            #expect(probe.foreignActions == 0)
        } else if fault.contains("_route_") {
            #expect(geometry.horizontal == nil)
            #expect(probe.leafPresses == 2)
            if fault.hasSuffix("_gone") {
                #expect(recovered && probe.viewportWrites == 0)
                #expect(held.effects.restoration == "partially_restored")
                #expect(held.effects.mixerOriginBefore == [-55, 350])
                #expect(held.effects.mixerOriginAfter == [-144, 350])
                var restoration = AccessibilityChannel.StackRestoration()
                restoration.recordScroll(recovered, held.effects)
                let fields = AccessibilityChannel.scrollFields(held.effects)
                #expect(fields["restoration"] as? String == "partially_restored")
                let exact = try #require(fields["mixer_scroll_restored"] as? Bool)
                #expect(!exact && restoration.restored)
            } else if fault.hasSuffix("_off_one") || fault.hasSuffix("_stop") || fault.hasSuffix("_project") {
                #expect(!recovered)
                #expect(held.effects.restoration != "partially_restored")
            } else {
                #expect(recovered && probe.viewportWrites == 1)
                #expect(held.observedMixerViewportGeometry()?.frames == geometry.frames)
            }
        } else if fault.contains("_transient") {
            #expect(geometry.horizontal == nil)
            #expect(probe.leafPresses == 2 && probe.foreignActions == 0)
            let comesBack = fault.hasSuffix("_transient") || fault.hasSuffix("_short") || fault.hasSuffix("_early")
                || fault.hasSuffix("_estimate_exact") || fault.hasSuffix("_estimate_corrected")
            if fault.hasSuffix("_early") { #expect(probe.outputValueReads > 2) }
            if !comesBack { #expect(held.effects.restoration == "not_restored") }
            #expect(comesBack ? recovered : !recovered)
            let blocked = fault.hasSuffix("_gone") || fault.hasSuffix("_project")
            let twice = fault.hasSuffix("_estimate_corrected") || fault.hasSuffix("_estimate_miss")
            #expect(probe.viewportWrites == (blocked ? 0 : twice ? 2 : 1))
            if blocked || fault.hasSuffix("_estimate_fade") || fault.hasSuffix("_estimate_other_file") {
                #expect(probe.injected)
            }
            if recovered { #expect(held.observedMixerViewportGeometry()?.frames == geometry.frames) }
        } else if nativeViewport && !["native_hidden_horizontal", "native_hidden_horizontal_gutter", "native_hidden_vertical",
            "native_hidden_horizontal_initial_observation", "native_hidden_vertical_initial_observation",
            "native_hidden_horizontal_initial_observation_stop_reference",
            "native_hidden_horizontal_initial_observation_exposed", "native_hidden_vertical_initial_observation_exposed",
            "native_hidden_horizontal_initial_observation_exposed_mixed",
            "native_hidden_horizontal_initial_observation_publication_reference",
            "native_hidden_horizontal_initial_observation_publication_stop"].contains(fault) || stopFault != nil {
            #expect(!recovered)
            #expect(probe.viewportWrites == (fault.hasSuffix("_ack_only") ? 1 : 0))
            #expect(probe.foreignActions == 0)
            if fault.hasSuffix("_late_document") || fault.contains("_late_reference_") { #expect(probe.injected) }
        } else {
            #expect(recovered)
            if nativeViewport {
                #expect(probe.leafPresses == (fault.hasSuffix("_exposed") ? 0 : 2))
                #expect(probe.viewportWrites == (mixedViewport ? 3 : 1))
                #expect((f.builder.attributeValue(horizontal, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.25)
                #expect(held.observedMixerViewportGeometry()?.frames == geometry.frames)
            }
        }
    }

    @Test(arguments: ["output_end", "output_end_late"])
    func outputEndRestorationDoesNotScrollBackToAudio(_ profile: String) async throws {
        let probe = try await Self.runMixerViewportRecovery(profile)
        if profile == "output_end_late" { #expect(probe.injected) }
        #expect(probe.leafPresses == 1)
    }

    @Test("Scroll To actions renew native scope after deciding reads and clean up a failed opening",
          arguments: ["late_open", "late_leaf", "failed_open", "delayed_root", "native_container_parent",
                      "foreign_container_parent", "wrong_depth_parent", "missing_parent", "unread_parent", "late_competing_root",
                      "native_english_outputs", "native_korean_outputs", "native_japanese_outputs", "singular_filter_output",
                      "native_hidden_horizontal_route_transient_gone",
                      "native_hidden_horizontal_route_transient_estimate_reverse",
                      "native_hidden_horizontal_route_transient_estimate_fade",
                      "native_hidden_horizontal_route_transient_off_one",
                      "native_hidden_horizontal_route_transient_stop",
                      "native_hidden_horizontal_route_transient_late_reference_project",
                      "native_hidden_horizontal_transient", "native_hidden_horizontal_transient_short",
                      "native_hidden_horizontal_transient_early", "native_hidden_horizontal_transient_gone",
                      "native_hidden_horizontal_transient_estimate_exact", "native_hidden_horizontal_transient_estimate_corrected",
                      "native_hidden_horizontal_transient_estimate_miss", "native_hidden_horizontal_transient_estimate_fade",
                      "native_hidden_horizontal_transient_estimate_other_file",
                      "native_hidden_horizontal_transient_off_one", "native_hidden_horizontal_transient_late_reference_project",
                      "native_hidden_horizontal", "native_hidden_horizontal_gutter", "native_hidden_horizontal_vertical", "native_hidden_horizontal_foreign",
                      "native_hidden_horizontal_boolean", "native_hidden_horizontal_ack_only", "native_hidden_horizontal_late_document",
                      "native_hidden_horizontal_late_reference_project", "native_hidden_horizontal_late_reference_control",
                      "native_hidden_horizontal_late_reference_value",
                      "native_hidden_vertical", "native_hidden_vertical_ack_only", "native_hidden_vertical_foreign",
                      "native_hidden_vertical_boolean", "native_hidden_vertical_late_document",
                      "native_hidden_vertical_late_reference_project", "native_hidden_vertical_late_reference_control",
                      "native_hidden_vertical_late_reference_value",
                      "native_hidden_horizontal_initial_observation", "native_hidden_vertical_initial_observation",
                      "native_hidden_horizontal_initial_observation_late_reference_value",
                      "native_hidden_horizontal_initial_observation_before_selection",
                      "native_hidden_horizontal_initial_observation_stop_reference",
                      "native_hidden_horizontal_initial_observation_exposed",
                      "native_hidden_vertical_initial_observation_exposed",
                      "native_hidden_horizontal_initial_observation_exposed_mixed",
                      "native_hidden_horizontal_initial_observation_exposed_mixed_late_peer",
                      "native_hidden_horizontal_initial_observation_publication_reference",
                      "native_hidden_horizontal_initial_observation_publication_stop"])
    func mixerScrollToRecoveryOwnsItsLastActionBoundary(_ fault: String) async throws {
        let calibration = try await Self.runMixerViewportRecovery(fault)
        if fault == "late_open" { _ = try await Self.runMixerViewportRecovery(fault, parentFault: try #require(calibration.firstOpenParentRead)) }
        if fault == "late_leaf" { _ = try await Self.runMixerViewportRecovery(fault, childrenFault: try #require(calibration.firstLeafChildrenRead)) }
        if fault == "late_competing_root" { _ = try await Self.runMixerViewportRecovery(fault, childrenFault: try #require(calibration.firstLeafChildrenRead)) }
        if fault == "failed_open" { _ = try await Self.runMixerViewportRecovery(fault, failedOpen: true) }
        if fault.hasSuffix("_stop_reference") {
            _ = try await Self.runMixerViewportRecovery(fault, stopFault: try #require(calibration.initialStopsAtWrite))
        }
        if fault.hasSuffix("_publication_reference") {
            #expect(calibration.referencesAfterInverse > 1)
            _ = try await Self.runMixerViewportRecovery(fault, publicationReferenceFault: calibration.referencesAfterInverse)
        }
        if fault.hasSuffix("_publication_stop") {
            #expect(calibration.stopsAfterInverse > 1)
            _ = try await Self.runMixerViewportRecovery(fault, publicationStopFault: calibration.stopsAfterInverse)
        }
    }

    @Test("An existing Bus output goal uses the current checked receiver and owns only its conditional inverse",
          arguments: ["forward", "physical_before", "cancel", "physical_input", "physical_cancel", "popup_both_retired", "late_peer", "late_project", "external_peer"])
    func canonicalObservedExistingBusExecutes(_ outcome: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_" + outcome)
    }

    @Test("Existing Bus output discovery preserves its verified inverse without selecting unrelated headers")
    func canonicalBusOutputDiscoveryVisitsOnlyNeededReceivers() async throws {
        let f = try Fixture(fourTracks: true)
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_arrival_physical_cancel", fixture: f)
        #expect(f.routingDestinationPresses == 2, "Reach both the actual forward and verified owned inverse")
        #expect(f.inputMenuPresses > 0, "Receiver menus remain independently checked")
        let executionSelections = Array(f.selections.dropFirst(f.canonicalOutputCaptureSelectionCount))
        #expect(!executionSelections.isEmpty)
        #expect(executionSelections.allSatisfy { $0 == 0 || $0 == 1 },
                "Original-source and positive receiver discovery must not visit unrelated headers")
    }

    @Test("A retired Bus-output source resolves captured receivers before unrelated headers")
    func canonicalBusOutputRetiredSourceVisitsOnlyNeededReceivers() async throws {
        let f = try Fixture(fourTracks: true)
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_source_retired",
            fixture: f
        )
        #expect(f.routingReplacement != nil, "Reach actual post-popup source retirement")
        let executionSelections = Array(f.selections.dropFirst(f.canonicalOutputCaptureSelectionCount))
        #expect(!executionSelections.isEmpty)
        #expect(executionSelections.allSatisfy { $0 == 0 || $0 == 1 },
                "Source renewal must not visit unrelated headers")
    }

    @Test("A delayed receiver-popup census redraw reacquires its exact checked Bus owner",
          arguments: ["", "_geometry_missing_horizontal", "_geometry_missing_vertical"])
    func canonicalBusOutputReacquiresDelayedReceiverCensus(_ suffix: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_both_delayed_census" + suffix,
            fixture: f
        )
        #expect(f.routingDelayedReceiverRedrawInjected,
            "Reach the post-Cancel original-header proof before retiring its full Mixer census; armed=\(f.routingDelayedReceiverRedrawArmed), renewal_triggered=\(f.routingDelayedReceiverRenewalTriggered), census_reads=\(f.routingDelayedReceiverCensusReads), input_presses=\(f.inputMenuPresses), input_cancels=\(f.inputMenuCancels), destination_presses=\(f.routingDestinationPresses), replacements=\(f.routingReplacement != nil)/\(f.routingOtherReplacement != nil), selections=\(f.selections)")
        #expect(f.routingDelayedReceiverFocusWrites.count == 1,
            "The retired native focus needs exactly one bounded successor handoff")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(
            f.app, kAXFocusedUIElementAttribute as String, runtime: f.logic().ax))
        let selected = try #require(f.builder.attributeValue(
            f.mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement])
        #expect(selected.count == 1 && CFEqual(focus, selected[0]),
            "The original-header inverse must finish on the exact current selected child")
    }

    @Test("A delayed receiver-popup redraw refuses an unlanded or foreign focus handoff",
          arguments: ["ack_only", "foreign_focus"])
    func canonicalBusOutputRefusesUnrestoredDelayedReceiverFocus(fault: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_both_delayed_census_\(fault)",
            fixture: f
        )
        #expect(f.routingDelayedReceiverRedrawInjected)
        #expect(f.routingDelayedReceiverFocusWrites.count == 1,
            "A refused handoff is bounded; it must not retry focus or source selection")
        #expect(f.routingDestinationPresses == 1,
            "Focus acknowledgement or foreign landing cannot authorize a guessed inverse")
    }

    @Test("A delayed receiver redraw re-proves scope after the last focus-boundary reads",
          arguments: ["document", "focused_window", "selected_header", "deciding_document", "geometry_document"])
    func canonicalBusOutputRefusesDelayedReceiverScopeLossAtFocusActionBoundary(fault: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_both_delayed_census_action_\(fault)",
            fixture: f
        )
        #expect(f.routingDelayedReceiverRedrawInjected)
        #expect(f.routingDelayedReceiverActionBoundaryInjected,
            "Reach the exact post-scope focus read immediately before the native focus setter")
        #expect(f.routingDelayedReceiverFocusWrites.isEmpty,
            "A document, focused-window, or selected-header change cannot authorize a replacement focus write")
        #expect(f.routingDestinationPresses == 1,
            "The rejected handoff cannot continue to a guessed inverse")
    }

    @Test("A delayed receiver handoff requires matching Mixer geometry",
          arguments: ["missing",
                      "horizontal_control", "horizontal_value", "horizontal_frame",
                      "vertical_control", "vertical_value", "vertical_frame", "layout"])
    func canonicalBusOutputRequiresExactDelayedReceiverMixerGeometry(fault: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_both_delayed_census_geometry_\(fault)",
            fixture: f
        )
        #expect(f.routingDelayedReceiverRedrawInjected)
        if !fault.hasPrefix("missing") {
            #expect(f.routingDelayedReceiverGeometryInjected,
                "Mutate only the complete native Mixer geometry after its before-image exists")
        }
        #expect(f.routingDelayedReceiverFocusWrites.isEmpty,
            "Missing or changed native Mixer geometry cannot authorize a replacement focus write")
        #expect(f.routingDestinationPresses == 1,
            "The rejected handoff cannot continue to a guessed inverse")
    }

    @Test("A failed receiver read cannot widen delayed-census recovery",
          arguments: ["receiver_only", "transient_current_index", "selected_header"])
    func canonicalBusOutputRefusesUnqualifiedDelayedReceiverRecovery(fault: String) async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_popup_both_delayed_census_recovery_\(fault)",
            fixture: f
        )
        #expect(f.routingDelayedReceiverRecoveryInjected,
            "Reach the exact failed receiver-read recovery boundary")
        #expect(f.routingDelayedReceiverFocusWrites.isEmpty,
            "Partial retirement, transient unreadability, or a changed selected header cannot write focus")
        #expect(f.routingDestinationPresses == 1,
            "An unqualified recovery cannot add an inverse after the verified forward write")
    }

    @Test("Bus departure reuses the exact source, protected footprint and conditional Bus inverse",
          arguments: ["forward", "stereo", "cancel", "late_peer", "late_project", "post_write_loss", "ack_only", "newer", "retired", "physical_input", "physical_cancel", "changed_source_input", "changed_receiver_input", "misleading_receiver", "popup_source", "popup_receiver", "popup_source_retired", "popup_both_retired", "external_peer"])
    func canonicalBusDepartureExecutesOnlyItsCapturedOutput(outcome: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_" + outcome)
    }

    @Test("Bus prerequisite reads refuse lost native custody before physical Help",
          arguments: ["source_document", "source_editor", "physical_editor", "receiver_document"])
    func canonicalBusDeparturePrerequisitesGuardPhysicalHelp(fault: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_prereq_" + fault)
    }

    @Test("An explicit No Output policy retains the checked source in its existing canonical output task")
    func canonicalNoOutputPreviewUsesTheCapturedPair() async throws {
        try await assertCanonicalPhysicalOutput(mode: "preview_no_output")
    }

    @Test("Canonical No Output and a fresh Stereo return use the retained source and public apply contract",
          arguments: ["canonical_no_output", "canonical_no_output_return"])
    func canonicalNoOutputExecutesOnlyItsCapturedSource(mode: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: mode)
    }

    @Test("Only the original application focus of its owned native neutral popup permits return",
          arguments: ["app_focus", "foreign_app_focus", "no_value_app_focus", "unread_window_app_focus", "absent_window_app_focus", "foreign_window_app_focus"])
    func canonicalNoOutputNativeApplicationFocusRemainsOwned(mode: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "canonical_no_output_return_" + mode)
    }

    @Test("Canonical No Output retains its existing fault and verified compensation boundaries",
          arguments: ["cancel", "late_peer", "late_project", "return_late_peer", "return_late_project", "ack_only", "newer", "retired", "post_write_loss"])
    func canonicalNoOutputRejectsLostCustodyAndCompensatesOnlyItsEffect(mode: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "canonical_no_output_" + mode)
    }

    @Test("No Output admission does not grant mixed goals or physical-output transitions",
          arguments: ["mixed_input", "mixed_name", "physical_before", "return_physical"])
    func canonicalNoOutputDoesNotExpandOtherContracts(mode: String) async throws {
        try await assertCanonicalPhysicalOutput(mode: "canonical_no_output_" + mode)
    }

    @Test("Single Output goal checks each receiver once before the deciding popup",
          arguments: ["stereo", "arrival_replacement_forward"])
    func singleOutputBeforeWriteMenus(_ mode: String) async throws {
        let f = try Fixture(fourTracks: mode != "stereo")
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_" + mode, fixture: f)
        #expect(f.routingDestinationPresses == 1)
        // Capture, one or two receiver Inputs, journal Output and deciding Output.
        #expect(f.routingMenusAtFirstWrite == (mode == "stereo" ? 4 : 5))
    }

    @Test("Canonical output cancellation retains independent Saga reads without duplicate adapter popup reads")
    func canonicalOutputCancellationDoesNotRepeatTheSagasIndependentReadback() async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        f.measureForwardOutputSampleTime = true
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_cancel", fixture: f)
        #expect(f.routingDestinationPresses == 2)
        #expect(f.inputMenuPresses == 12,
                "The immediate forward read may reuse its Bus receipt; the inverse still needs a fresh checked Output receipt after its caption readback")
        #expect(f.outputMenuPresses == 8,
                "Effect retention must reuse the forward Bus receipt but independently check the restored destination")
        let forwardOutputSampledAt = try #require(f.forwardOutputSampledAt)
        let firstOutputMenuOpenAfterForwardWriteAt = try #require(f.firstOutputMenuOpenAfterForwardWriteAt)
        #expect(forwardOutputSampledAt >= firstOutputMenuOpenAfterForwardWriteAt,
                "The retained live-independent sampled_at must follow the surviving Output-popup read that produced it")
    }

    @Test("Inverse scalar caption readback cannot replace its checked compensation receipt")
    func canonicalOutputCancellationRejectsPostInverseCheckmarkChange() async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_cancel_inverse_checkmark_change",
            fixture: f
        )
        #expect(f.routingLateScopeInjected,
            "Reach the actual boundary after the inverse scalar readback and before compensation publication")
        #expect(f.routingDestinationPresses == 2,
            "The counterexample changes only the checked destination after the owned inverse write")
    }

    @Test("Canonical output cancellation revalidates the exact Bus receipt after its source is renewed")
    func canonicalOutputCancellationRevalidatesRenewedBusPrerequisiteReceipt() async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        try await assertCanonicalPhysicalOutput(mode: "bus_departure_execute_cancel_popup_source_retired", fixture: f)
        #expect(f.routingReplacement != nil, "Reach the actual post-popup source renewal")
        #expect(f.routingDestinationPresses == 2)
        #expect(f.inputMenuPresses <= 25,
                "The renewed source/proof must bound the exact paths while effect retention, ownership and the inverse writer each revalidate live Input and Output checkmarks")
    }

    @Test("A changed checked Bus receiver revokes the retained output inverse before its write")
    func lateReceiverInputChangeRevokesRetainedOutputInverse() async throws {
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_changed_receiver_input",
            lateCheckedReceiverInputChange: true
        )
    }

    @Test("A changed checked Bus Output revokes the retained inverse even when its caption is unchanged")
    func lateOutputCheckmarkChangeRevokesRetainedOutputInverse() async throws {
        try await assertCanonicalPhysicalOutput(
            mode: "bus_departure_execute_arrival_forward",
            lateCheckedOutputChange: true
        )
    }

    @Test("A changed checked physical Output revokes the retained inverse even when its caption is unchanged")
    func latePhysicalOutputCheckmarkChangeRevokesRetainedOutputInverse() async throws {
        try await assertCanonicalPhysicalOutput(
            mode: "forward",
            lateCheckedOutputChange: true
        )
    }

    @Test("Canonical output exposes the actual forward and inverse child results without replacing its parent trace",
          arguments: ["forward", "cancel", "ack_only"])
    func canonicalOutputChildTracesReflectActualResults(mode: String) async throws {
        try await FeatureFlags.withAdr005OperationTraceForTests(true) {
            let f = try Fixture(), context = OperationTraceContext(), store = OperationTraceStore()
            defer { f.removeBundle() }
            try await OperationTraceStore.$shared.withValue(store) {
                try await OperationTraceContext.$current.withValue(context) {
                    try await assertCanonicalPhysicalOutput(mode: mode, fixture: f)
                }
            }
            let parentID = try #require(context.traceID)
            let parent = try #require(await store.trace(parentID))
            #expect(parent.operationID == "system.saga_execute")
            let children = await store.recent(limit: 128).filter { trace in
                trace.operationID == "mixer.set_output_verified" && trace.events.contains {
                    $0.phase == .requestReceived && $0.attributes["parent_trace_id"] == parentID.rawValue
                }
            }
            #expect(children.count == (mode == "cancel" ? 2 : 1), "Each actual output writer needs its own observable child")
            for child in children {
                #expect(child.traceID != parentID)
                #expect(child.events.filter { $0.phase == .writeBoundaryCrossed }.count == 1)
                #expect(child.events.contains {
                    $0.phase == .verificationCompleted && $0.attributes["readback_state"] == (mode == "ack_only" ? "B" : "A")
                }, "An ineffective acknowledged setter must never publish a verified A event")
                #expect(child.events.contains { $0.phase == .resultEmitted })
            }
            #expect(f.routingDestinationPresses == (mode == "cancel" ? 2 : 1))
        }
    }

    @Test("An unavailable input goal cannot authorize only the supported output subset")
    func mixedInputCannotExecuteOnlyItsSupportedOutput() async throws {
        try await assertCanonicalPhysicalOutput(mode: "mixed_input")
    }

    @Test("A footprint sample lies between two complete proofs and repeats none of them at its Help reads")
    func coupledFootprintDoesNotRepeatWholeOwnershipAtEveryMetadataRow() async throws {
        let f = try Fixture()
        defer { f.removeBundle() }
        f.measuringFootprintReads = true
        try await assertCanonicalPhysicalOutput(mode: "coupled_menu_overlay", fixture: f)
        let footprints = f.footprintReads.filter {
            $0.value.names.count == f.strips.count && $0.value.help > 0
        }
        #expect(!footprints.isEmpty, "Reach actual post-name complete protected reads and physical Help reads")
        // One complete proof per Help read took 141 s for 37 strips (#971). The witness reads the document.
        for (key, sample) in footprints {
            #expect(f.footprintTransportCensuses[key, default: 0] == 0 && sample.record == 0)
            #expect(sample.firstDocument != nil)
        }
        #expect(f.routingNameWrites == ["Selected Canonical"] && f.routingDestinationPresses == 1)
    }
}
