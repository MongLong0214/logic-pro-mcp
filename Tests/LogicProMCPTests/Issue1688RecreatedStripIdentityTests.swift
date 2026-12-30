@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1688 live L1Org35bInner (ko-KR, 35 tracks, focus on the Tracks rail): selecting
/// header 4 made Logic re-create the AX element of Mixer strip 4. The count stayed 40, but the
/// held census compared element identity, declared the population moved, lost custody and never
/// put the user's selection back. A strip is the same strip when its stable identity (role,
/// name field, frame in the Mixer) at the same index is unchanged; anything else still refuses.
@Suite("Issue1688 re-created strip identity", .serialized)
struct Issue1688RecreatedStripIdentityTests {
    typealias Fixture = Issue965HeldSelectionAssociationTests.Fixture
    private static let trackCount = 6

    private struct Outcome {
        let pairs: Int
        let effects: SessionPopulationObservation.UIEffects
        let headerSelection: [Bool?]
        let mixerSelection: [AXUIElement]
        let focus: AXUIElement?
    }

    private static func railFocusedFixture(trackCount: Int = trackCount) throws -> Fixture {
        let f = try Fixture(trackCount: trackCount)
        for (index, strip) in f.strips.enumerated() {
            f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 50, width: 100, height: 300)
        }
        f.selectionKeepsPassiveRailFocus = true
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
        let rail = f.rail
        f.routingReadResult = { element, attribute in
            if CFEqual(element, rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        return f
    }

    /// Logic's re-creation: a new element (and new name field) takes strip `index`'s place at
    /// the same frame; the old element no longer exposes its name.
    static func recreate(_ f: Fixture, strip index: Int, id: Int, name: String) {
        let old = f.recreatedStrips[index] ?? f.strips[index]
        let fresh = f.builder.element(id), field = f.builder.element(id + 1)
        f.builder.setRole(fresh, kAXLayoutItemRole as String)
        f.builder.setAttribute(fresh, kAXNumberOfCharactersAttribute as String, 0)
        f.builder.setAttribute(fresh, kAXInsertionPointLineNumberAttribute as String, 0)
        f.builder.setRole(field, kAXTextFieldRole as String)
        f.builder.setAttribute(field, kAXDescriptionAttribute as String, "Name")
        f.builder.setAttribute(field, kAXValueAttribute as String, name)
        f.builder.setChildren(fresh, [field])
        f.builder.setFrame(fresh, x: CGFloat(index) * 100, y: 50, width: 100, height: 300)
        f.builder.setChildren(old, [])
        var children = f.builder.makeAXRuntime().children(f.mixer)
        children[index] = fresh
        f.builder.setChildren(f.mixer, children)
        f.recreatedStrips[index] = fresh
    }

    private static func associate(_ f: Fixture) async throws -> Outcome {
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let (pairs, effects) = try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                                                  allHeldHeaders: true)
            return (pairs.count, association.effects)
        }
        let selected = f.builder.attributeValue(f.mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement] ?? []
        let focus = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String)
        return Outcome(pairs: pairs, effects: effects,
            headerSelection: f.headers.map { f.builder.attributeValue($0, kAXSelectedAttribute as String) as? Bool },
            mixerSelection: selected, focus: focus.map { $0 as! AXUIElement })
    }

    private static var originalHeaderSelection: [Bool?] {
        [true] + Array(repeating: false, count: trackCount - 1)
    }

    /// The live defect: selecting strip 4 replaces its element with the same name and frame.
    /// The association completes and the user's selection is put back.
    @Test func aStripRecreatedWithTheSameIdentityKeepsCustodyAndRestores() async throws {
        let f = try Self.railFocusedFixture()
        let name = f.builder.attributeValue(f.builder.element(f.nameFieldID(4)), kAXValueAttribute as String) as? String
        f.routingSelection = { index in
            if index == 4, f.recreatedStrips[4] == nil {
                Self.recreate(f, strip: 4, id: 1_994_000, name: name ?? "")
            }
        }
        let outcome = try await Self.associate(f)
        #expect(f.recreatedStrips[4] != nil, "the replacement happened")
        #expect(outcome.pairs == Self.trackCount, "\(outcome.effects)")
        #expect(outcome.effects.reason == nil)
        #expect(outcome.effects.restoration == "restored")
        #expect(outcome.headerSelection == Self.originalHeaderSelection)
        #expect(outcome.mixerSelection.count == 1 && CFEqual(outcome.mixerSelection[0], f.strips[1]))
        let focus = try #require(outcome.focus)
        #expect(CFEqual(focus, f.rail))
    }

    /// A different track at index 4 (same count, same frame, another name) is a moved
    /// population and still refuses.
    @Test func aDifferentTrackIdentityAtTheSameIndexStillRefuses() async throws {
        let f = try Self.railFocusedFixture()
        f.routingSelection = { index in
            if index == 4, f.recreatedStrips[4] == nil {
                Self.recreate(f, strip: 4, id: 1_994_000, name: "Another Track")
            }
        }
        let outcome = try await Self.associate(f)
        #expect(f.recreatedStrips[4] != nil, "the replacement happened")
        #expect(outcome.pairs == 0)
        #expect(outcome.effects.reason != nil)
        #expect(outcome.effects.restoration != "restored" || outcome.headerSelection == Self.originalHeaderSelection,
                "restored is reported only with the original selection read back")
    }

    /// The inverse write itself makes Logic re-create the originally selected strip. The
    /// restored selection is proven only by re-resolving that strip by its stable identity.
    @Test func restorationIsVerifiedThroughTheReResolvedOriginalStrip() async throws {
        let f = try Self.railFocusedFixture()
        let name = f.builder.attributeValue(f.builder.element(f.nameFieldID(1)), kAXValueAttribute as String) as? String
        f.routingSelection = { index in
            if index == 0, f.selections.count > 1, f.recreatedStrips[1] == nil {
                Self.recreate(f, strip: 1, id: 1_994_100, name: name ?? "")
            }
        }
        let outcome = try await Self.associate(f)
        let fresh = try #require(f.recreatedStrips[1], "the inverse re-created the original strip")
        #expect(outcome.effects.reason == nil, "\(outcome.effects)")
        #expect(outcome.effects.restoration == "restored")
        #expect(outcome.headerSelection == Self.originalHeaderSelection)
        #expect(outcome.mixerSelection.count == 1 && CFEqual(outcome.mixerSelection[0], fresh))
        let focus = try #require(outcome.focus)
        #expect(CFEqual(focus, f.rail))
    }

    @Test func anUnselectedReplacementWithMatchingNameAndFrameStillRefuses() async throws {
        let f = try Self.railFocusedFixture()
        f.routingSelection = { index in
            if index == 4, f.recreatedStrips[5] == nil {
                Self.recreate(f, strip: 5, id: 1_994_200, name: "Duplicate")
            }
        }
        let result = try await Self.associate(f)
        #expect(f.recreatedStrips[5] != nil)
        #expect(result.pairs == 0)
        #expect(result.effects.reason != nil)
    }

    @Test(arguments: ["frame", "second", "role"])
    func selectedReplacementRejectsOtherChanges(_ change: String) async throws {
        let f = try Self.railFocusedFixture()
        f.routingSelection = { index in
            guard index == 4, f.recreatedStrips[4] == nil else { return }
            Self.recreate(f, strip: 4, id: 1_994_300, name: "Duplicate")
            guard let fresh = f.recreatedStrips[4] else { return }
            switch change {
            case "frame": f.builder.setFrame(fresh, x: 401, y: 50, width: 100, height: 300)
            case "role": f.builder.setRole(fresh, kAXGroupRole as String)
            default: Self.recreate(f, strip: 5, id: 1_994_400, name: "Duplicate")
            }
        }
        let result = try await Self.associate(f)
        #expect(f.recreatedStrips[4] != nil)
        #expect(result.pairs == 0)
        #expect(result.effects.reason != nil)
    }

    @Test(arguments: [1, 2])
    func firstMixerFallbackPreservesSelectedStack(disclosure: Int) async throws {
        let f = try Self.railFocusedFixture(trackCount: 4)
        f.fault = "no_op"
        let triangle = f.builder.element(1_995_151)
        f.builder.setRole(triangle, kAXDisclosureTriangleRole as String)
        f.builder.setAttribute(triangle, kAXValueAttribute as String, NSNumber(value: disclosure))
        f.builder.setChildren(triangle, [])
        f.builder.setChildren(f.headers[0], [triangle])
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.mixerSelection = { _ in false }
        let result = try await Self.associate(f)
        #expect(f.mixerSelectionWrites.isEmpty)
        #expect(result.pairs == 0)
        #expect(result.headerSelection == [true, false, false, false])
        #expect(result.mixerSelection.count == 1 && CFEqual(result.mixerSelection[0], f.strips[1]))
    }

    @Test(arguments: [0, 1, 2])
    func mixerFallbackStopsBeforeProbingStackMembers(disclosure: Int) async throws {
        let f = try Self.railFocusedFixture(trackCount: 4)
        f.fault = "no_op"
        let triangle = f.builder.element(1_995_150)
        f.builder.setRole(triangle, kAXDisclosureTriangleRole as String)
        f.builder.setAttribute(triangle, kAXValueAttribute as String, NSNumber(value: disclosure))
        f.builder.setChildren(triangle, [])
        f.builder.setChildren(f.headers[1], [triangle])
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.mixerSelection = { candidate in
            guard let slot = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            let index = [1, 0, 2, 3][slot]
            for (i, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, i == index)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            return true
        }
        let result = try await Self.associate(f)
        let count = disclosure == 0 ? 4 : 2
        #expect(f.mixerSelectionWrites.count == count)
        #expect(result.pairs == count)
        #expect(result.headerSelection == [true, false, false, false])
        #expect(result.mixerSelection.count == 1 && CFEqual(result.mixerSelection[0], f.strips[1]))
        #expect(result.effects.restoration == "restored")
    }

    @Test func mixerFallbackRenewsTheChosenStripAndItsInverse() async throws {
        let f = try Self.railFocusedFixture(trackCount: 2)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.mixerSelection = { candidate in
            guard let slot = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            Self.recreate(f, strip: slot, id: 1_995_000 + slot * 2, name: "Duplicate")
            for (i, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, i == 1 - slot)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.recreatedStrips[slot]!])
            return true
        }
        let result = try await Self.associate(f)
        #expect(result.pairs == 2, "\(result.effects)")
        #expect(result.headerSelection == [true, false])
        #expect(result.effects.restoration == "restored")
        #expect(f.mixerSelectionWrites.count == 2)
    }

    /// #971, Logic 13.0.1, 12-28: reading an Input menu made Logic replace 28 of 37 strip elements.
    /// The names came from the inspection; two of the strips share one name.
    @Test(arguments: ["redrawn", "unnamed_custody", "renamed", "removed", "added", "moved", "document",
                      "not_our_menu", "before_our_press", "redrawn_focus_on_mixer_group"])
    func onlyTheSameStripsDrawnAgainKeepTheHeldProof(change: String) throws {
        let f = try Self.railFocusedFixture()
        defer { f.removeBundle() }
        // #291, 13.0.1, 12-29: with the focus on the Mixer's group the focus check asks the selected strip for its role.
        let groupFocus = change == "redrawn_focus_on_mixer_group"
        if groupFocus {
            let b = f.builder, pane = b.element(1_997_000)
            b.setRole(pane, kAXGroupRole as String); b.setAttribute(pane, kAXDescriptionAttribute as String, "Mixer")
            b.setAttribute(pane, kAXWindowAttribute as String, f.window)
            b.setRole(f.mixer, kAXLayoutAreaRole as String); b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            b.setChildren(pane, [f.mixer])
            b.setChildren(f.window, b.makeAXRuntime().children(f.window).map { CFEqual($0, f.mixer) ? pane : $0 })
            b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, pane)
            f.routingReadResult = { element, attribute in
                CFEqual(element, pane) && ["AXValue", "AXSelectedText", "AXNumberOfCharacters", "AXInsertionPointLineNumber"].contains(attribute)
                    ? .failure(.init(raw: AXError.attributeUnsupported.rawValue)) : nil
            }
        }
        let nameKey = kAXValueAttribute as String
        f.builder.setAttribute(f.builder.element(f.nameFieldID(3)), nameKey, "Twin")
        f.builder.setAttribute(f.builder.element(f.nameFieldID(4)), nameKey, "Twin")
        let names = AXMixerStripBinding.stripLabels(f.strips, runtime: f.logic().ax)
        try #require(names.count == f.strips.count)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "project.apply_session_repair"))
        defer { gate.release(claim) }
        // A redraw between a write and its reading is an exact copy too; only its cause differs.
        let menu = AccessibilityChannel.OwnInputMenu()
        if change != "before_our_press" { menu.press() }
        try AccessibilityChannel.$ownInputMenu.withValue(change == "not_our_menu" ? nil : menu) {
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: groupFocus))
            func binding(_ strip: AXUIElement) -> AXMixerStripBinding.Binding {
                .init(window: f.window, mixer: f.mixer, strip: strip, document: held.document)
            }
            if change != "unnamed_custody" {
                held.retainCensusLabels(f.strips.indices.map { i in
                    var row = ChannelStripState(trackIndex: i)
                    row.name = names[i]
                    row.physicalBinding = binding(f.strips[i])
                    return row
                })
            }
            if change == "moved" {
                // The twins changed places: every name still agrees, the elements do not.
                var strips = f.strips
                strips.swapAt(3, 4)
                f.builder.setChildren(f.mixer, strips)
            } else {
                for i in f.strips.indices {
                    Self.recreate(f, strip: i, id: 1_995_000 + i * 10,
                                  name: change == "renamed" && i == 2 ? "Another" : names[i])
                    if groupFocus { f.builder.removeAttribute(f.strips[i], kAXRoleAttribute as String) }
                }
            }
            var live = f.builder.makeAXRuntime().children(f.mixer)
            if change == "removed" { live.removeLast() }
            if change == "added" {
                let extra = f.builder.element(1_996_000)
                f.builder.setRole(extra, kAXLayoutItemRole as String)
                f.builder.setChildren(extra, [])
                live.append(extra)
            }
            f.builder.setChildren(f.mixer, live)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [live[1]])
            if change == "document" {
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Other.logicx")
            }
            let agrees: Bool = held.permitsRead() == change.hasPrefix("redrawn")
            #expect(agrees, "\(change)")
            if change.hasPrefix("redrawn") {
                #expect(held.readOriginalMixerIndex(for: binding(f.strips[1])) == nil, "a retired binding is not rebound")
                #expect(held.readOriginalMixerIndex(for: binding(live[4])) == 4)
            }
        }
        }
    }

    /// #971: between two complete proofs one Help read asks for this witness, not for a census.
    @Test(arguments: ["unchanged", "focus", "selection", "document"])
    func aSampleWitnessSeesWhatWouldSpoilTheNextHelpRead(change: String) throws {
        let f = try Self.railFocusedFixture()
        defer { f.removeBundle() }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "project.apply_session_repair"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            let witness = try #require(held.sampleWitness())
            switch change {
            case "focus": f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
            case "selection": f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Other.logicx")
            default: break
            }
            let agrees: Bool = held.holds(witness) == (change == "unchanged")
            #expect(agrees, "\(change)")
            // The complete proof after the sample still decides.
            let proved: Bool = held.permitsRead() == (change == "unchanged")
            #expect(proved, "\(change)")
        }
    }

    /// #971, 13.0.1, 12-28 02:55 and 02:56: closing a receiver's Input menu replaced 28 and 29 of
    /// 37 strips, once the receiver among them. Everything built on the old elements follows once.
    @Test(arguments: ["redrawn", "menu_open", "twice_without_proof", "renamed", "not_our_menu"])
    func aRenewalFollowsOneProvedRedraw(change: String) throws {
        let f = try Self.railFocusedFixture()
        defer { f.removeBundle() }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "project.apply_session_repair"))
        defer { gate.release(claim) }
        // A redraw between a write and its reading is an exact copy too; only its cause differs.
        let menu = AccessibilityChannel.OwnInputMenu()
        if change != "before_our_press" { menu.press() }
        try AccessibilityChannel.$ownInputMenu.withValue(change == "not_our_menu" ? nil : menu) {
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let logic = f.logic()
            let scope = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: logic, expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            scope.retainCensusLabels()
            func binding(_ strip: AXUIElement) -> AXMixerStripBinding.Binding {
                .init(window: f.window, mixer: f.mixer, strip: strip, document: scope.document)
            }
            func pair(_ header: Int, _ strip: Int) -> AccessibilityChannel.HeldSelectionAssociation.Pair {
                .init(track: .init(window: f.window, header: f.headers[header], document: scope.document, runtime: logic),
                      strip: binding(f.strips[strip]))
            }
            let source = pair(0, 1)
            let roster = AccessibilityChannel.OriginalHeaderSourceRenewal(pair: source, index: 1,
                original: source.strip, originalTrack: source.track, observation: scope,
                observedPairs: [source, pair(4, 4)])
            #expect(roster.current(runtime: logic) === roster, "nothing to follow")

            let names = AXMixerStripBinding.stripLabels(f.strips, runtime: logic.ax)
            func redraw(_ base: Int) {
                for i in f.strips.indices {
                    Self.recreate(f, strip: i, id: base + i * 10,
                                  name: change == "renamed" && i == 3 ? "Another" : names[i])
                }
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                                       [f.builder.makeAXRuntime().children(f.mixer)[1]])
            }
            redraw(1_997_000)
            if change == "menu_open" {
                let menu = f.builder.element(1_999_000)
                f.builder.setRole(menu, kAXMenuRole as String)
                f.builder.setChildren(f.mixer, f.builder.makeAXRuntime().children(f.mixer) + [menu])
            }
            if change == "twice_without_proof" {
                // A passive Help question binds the first redraw but is no complete proof.
                _ = scope.permitsPassiveFocusRead()
                redraw(1_998_000)
            }
            let live = f.builder.makeAXRuntime().children(f.mixer)
            let followed = roster.current(runtime: logic)
            #expect(!roster.permits(runtime: logic), "the retired pair is never proved again")
            guard change == "redrawn" else {
                #expect(followed == nil, "\(change)")
                return
            }
            let next = try #require(followed)
            #expect(CFEqual(next.pair.strip.strip, live[1]))
            #expect(CFEqual(next.observedPairs[1].strip.strip, live[4]))
            #expect(next.original.matches(source.strip) && next.pair.track.matches(source.track))
            #expect(CFEqual(scope.successor(of: binding(f.strips[5])).strip, live[5]))
            #expect(next.current(runtime: logic) === next)
        }
        }
    }

    /// #971, 13.0.1, 12-28 03:40:16: strips 0 to 7 were new elements outside the view after a
    /// redraw, and their inserts had no name yet (LB-204). Only that asks for a drawing visit.
    @Test(arguments: ["undrawn", "same_element", "never_read", "readable", "renamed", "other_document"])
    func onlyANewUnreadPeerAsksToBeDrawn(change: String) {
        let b = FakeAXRuntimeBuilder()
        func strip(_ element: Int, observed: Bool, name: String = "Peer", document: String = "file:///tmp/A.logicx")
            -> ChannelStripState {
            var row = ChannelStripState(trackIndex: 0)
            row.name = name
            row.pluginsFullyObserved = observed
            row.physicalBinding = .init(window: b.element(1), mixer: b.element(2), strip: b.element(element),
                                        document: document)
            return row
        }
        let captured = strip(3, observed: change != "never_read")
        let live = strip(change == "same_element" ? 3 : 4, observed: change == "readable",
                         name: change == "renamed" ? "Other" : "Peer",
                         document: change == "other_document" ? "file:///tmp/B.logicx" : "file:///tmp/A.logicx")
        let agrees: Bool = ApprovedSessionRepair.isUndrawnPeer(captured: captured, live: live) == (change == "undrawn")
        #expect(agrees, "\(change)")
    }

    private func step(_ operation: OperationID, kind: String = "") -> SagaStep {
        .init(operationID: operation, targetRef: nil, params: ["kind": .string(kind)],
              expectedInverse: .init(operationID: operation, valueParameter: "name"))
    }

    @Test func laterMixerReadsAreRequiredBeforeEditing() {
        let edits = [step(.tracksSetColorVerified)] + Array(repeating: step(.tracksRename), count: 60)
            + [step(.tracksSortVerified)]
        let stacks = edits + [step(.tracksStack, kind: "summing"), step(.tracksStack, kind: "summing")]
        #expect(ApprovedSessionRepair.mixerPrerequisite(stacks, creatingAux: false) == 62)
        #expect(ApprovedSessionRepair.mixerPrerequisite(edits + [step(.tracksStack, kind: "folder")], creatingAux: false) == nil)
        let allocation = [step(.mixerSetSendOutputVerified), step(.mixerSetOutputVerified)]
        #expect(ApprovedSessionRepair.mixerPrerequisite(allocation, creatingAux: true) == 1)
        #expect(ApprovedSessionRepair.mixerPrerequisite(allocation, creatingAux: false) == nil)
    }

    @Test(arguments: ["cancelled", "receiver_census", "before_state_unavailable", "operation_timeout"])
    func stoppedPlanRetainsForwardStepAfterUndo(reason: String) throws {
        let plan = SagaPlan(steps: [step(.tracksSetColorVerified), step(.tracksRename), step(.tracksStack, kind: "summing")],
            idempotencyKey: "test", canonicalPlanID: "plan", canonicalDigest: "digest",
            canonicalStepIDs: ["colors", "name", "stack"])
        var journal = (0..<2).map { index in
            CompensationJournalRecord(stepIndex: index, beforeState: nil, writeBoundaryCrossed: true,
                verificationEvidence: .init(disposition: .applied, readback: nil),
                compensationEvidence: .init(disposition: .verified, executionResult: nil, readback: nil))
        }
        if reason == "receiver_census" || reason == "before_state_unavailable" {
            journal.append(.init(stepIndex: 2, beforeState: nil,
                executionResult: reason == "receiver_census"
                    ? .init(state: .stateC, writeBoundaryCrossed: false, detail: reason) : nil,
                verificationEvidence: .init(disposition: .notApplied, readback: nil)))
        }
        let outcome = SagaOutcome(idempotencyKey: "test", state: .fullyCompensated, complete: false,
            journal: journal, stateHistory: [.running, .fullyCompensated], preflightIssues: [],
            stopReason: reason == "cancelled" ? reason : nil)
        let stored = SagaWire.storedOutcome(plan: plan, outcome: outcome,
            deadlineExpired: reason == "operation_timeout")
        let body = try #require(SagaWire.jsonObject(stored.body) as? [String: Any])
        #expect(body["stopped_step"] as? String == "stack")
        #expect(body["stopped_step_index"] as? Int == 2)
        #expect(body["stop_reason"] as? String == reason)
        let rows = try #require(body["step_status"] as? [[String: String]])
        #expect(rows[0]["status"] == "recovered")
        if reason == "cancelled" { #expect(rows[2]["status"] == "not_run") }
    }

    /// The Mixer stood at Outputs: going there again draws nothing.
    @Test func drawingVisitsTheOtherEndFirstAndReturns() {
        typealias Held = AccessibilityChannel.HeldSelectionAssociation
        #expect(Held.scrollEnds(drawingAll: true, clippedStart: true) == ["audio", "output"])
        #expect(Held.scrollEnds(drawingAll: true, clippedStart: false) == ["output", "audio"])
        #expect(Held.scrollEnds(drawingAll: false, clippedStart: true) == ["output", "audio"])
    }

    /// #971: which strip reads a bus, from the source's own Output menu (13.0.1: `Bus 1 → Session Room`).
    /// Whatever this does not decide goes the old way, through the receivers' menus.
    @Test(arguments: ["agrees", "changed_label", "unread_label", "generic_label", "renamed_strip", "same_name_twice",
                      "two_strips_show_the_bus", "no_reader_named", "other_reader", "source_reads_a_bus",
                      "source_name_twice", "second_bus_unproved"])
    func onlyAnUnambiguousReaderProvesAnInput(change: String) {
        var names = ["Session 004", "Kick", "Session Room", "Session Delay"]
        var inputs: [String?] = ["Input 1", nil, "Bus 1", "Bus 2"]
        var live = [2: "Bus 1", 3: "Bus 2"]
        var readers = [1: "Session Room", 2: "Session Delay"]
        switch change {
        case "changed_label": live[2] = "Bus 3"
        case "unread_label": live[2] = nil
        case "generic_label": live[2] = "Input"
        case "renamed_strip": names[2] = "Hall"
        case "same_name_twice": names[1] = "Session Room"
        case "two_strips_show_the_bus": inputs[1] = "Bus 1"
        case "no_reader_named": readers[1] = nil
        case "other_reader": readers[1] = "Session Delay"
        case "source_reads_a_bus": readers[7] = "Session 004"
        case "source_name_twice": names[1] = "Session 004"
        case "second_bus_unproved": readers[2] = nil
        default: break
        }
        let proved = ApprovedSessionRepair.menuProvesInputs([1, 2], readers: readers, source: 0,
            names: names, capturedInputs: inputs, liveInputs: live)
        let agrees: Bool = proved == (change == "agrees")
        #expect(agrees, "\(change)")
    }

    @Test func aBusEntryNamesItsReader() {
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "Bus 1 → Session Room") == "Session Room")
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "버스 7 → Aux 1") == "Aux 1")
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "Bus 2 → A → B") == "A → B")
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "Bus 7") == nil)
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "Bus 7 → ") == nil)
        #expect(OutputAssignment.busReader(ofMenuItemTitle: "Vocals → Aux 1") == nil)
    }
}
