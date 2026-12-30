@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

extension Issue965HeldSelectionAssociationTests {
    @Test func libraryViewportRebuildDoesNotRevokeHeldTracksViewport() async throws {
        let f = try Fixture(withViewport: true)
        let library = f.builder.element(1_965_750)
        let originalLibraryScroll = f.builder.element(1_965_751)
        let replacementLibraryScroll = f.builder.element(1_965_752)
        f.builder.setRole(library, kAXBrowserRole as String)
        f.builder.setAttribute(library, kAXDescriptionAttribute as String,
            AXLocalePolicy.libraryPanelLabel.canonical)
        for scroll in [originalLibraryScroll, replacementLibraryScroll] {
            f.builder.setRole(scroll, kAXScrollBarRole as String)
            f.builder.setAttribute(scroll, kAXValueAttribute as String, NSNumber(value: 0))
            f.builder.setAttributeSettable(scroll, kAXValueAttribute as String, true)
            f.builder.setChildren(scroll, [])
        }
        f.builder.setChildren(library, [originalLibraryScroll])
        f.builder.setChildren(f.window,
            f.builder.makeAXRuntime().children(f.window) + [library])
        f.routingSelection = { index in
            if index == 1 { f.builder.setChildren(library, [replacementLibraryScroll]) }
        }

        let body = try await inspect(f)

        #expect(f.selections == [1, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2,
            "An exact Library redraw is outside the retained Tracks/Mixer viewport custody")
        #expect(f.scrollWrites.isEmpty, "Library redraw must not authorize a viewport inverse")
    }

    @Test("A selected open stack keeps its physical Mixer relationship across strip orders",
          arguments: ["strip", "pane", "toolbar", "legend", "contents", "stranger", "document", "selection", "child", "foreign", "scroll", "duplicate"], [false, true])
    func openStackMixerCustody(profile: String, allView: Bool) async throws {
        let fallback = profile == "scroll" || profile == "duplicate"
        let f = try Fixture(withViewport: fallback)
        let b = f.builder
        let disclosure = b.element(1_965_880)
        b.setRole(disclosure, kAXDisclosureTriangleRole as String)
        b.setAttribute(disclosure, kAXValueAttribute as String, NSNumber(value: 1))
        b.setChildren(disclosure, [])
        b.setChildren(f.headers[0], [disclosure])
        let pane = b.element(1_965_881), toolbar = b.element(1_965_882)
        b.setRole(f.mixer, kAXLayoutAreaRole as String)
        for group in [pane, toolbar] {
            b.setRole(group, kAXGroupRole as String)
            b.setAttributeSettable(group, kAXValueAttribute as String, false)
        }
        for element in [pane, toolbar, f.mixer] {
            b.setAttribute(element, kAXDescriptionAttribute as String, "믹서")
        }
        b.setChildren(f.window, [f.rail, pane, b.element(1_965_720)] + (fallback ? [f.scroll] : []))
        b.setChildren(pane, [toolbar, f.mixer])
        b.setChildren(toolbar, [])
        b.setChildren(f.strips[1], []) // no name field on the selected master
        b.setChildren(f.mixer, allView ? f.strips : Array(f.strips.reversed()))
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        if profile != "strip" {
            let group = profile == "pane" || fallback ? pane : toolbar
            if ["legend", "contents", "stranger"].contains(profile) {
                let chain = (0..<5).map { b.element(1_965_900 + $0) }
                let roles = ["AXGroup", "AXGroup", "AXSplitGroup", "AXSplitGroup", "AXScrollArea"]
                for (element, role) in zip(chain, roles) { b.setRole(element, role) }
                b.setChildren(f.window, [chain[0], pane, b.element(1_965_720)])
                for i in 0..<2 { b.setChildren(chain[i], [chain[i + 1]]) }
                let railSplit = b.element(1_965_906)
                b.setRole(railSplit, "AXSplitGroup")
                b.setChildren(chain[2], [chain[3], railSplit])
                b.setChildren(railSplit, [chain[4]])
                b.setChildren(chain[4], [f.rail])
                b.setChildren(pane, [f.mixer])
                if profile == "legend" {
                    b.setChildren(chain[3], [group])
                    b.setAttribute(group, kAXDescriptionAttribute as String, "트랙 범례")
                } else {
                    // 13.0.1, 2026-12-28: the focus stood on the contents right after opening, and no track got its strip.
                    let scroll = b.element(1_965_907)
                    b.setRole(scroll, "AXScrollArea")
                    b.setChildren(scroll, [group])
                    b.setChildren(profile == "contents" ? railSplit : f.window,
                        profile == "contents" ? [chain[4], scroll] : [chain[0], pane, b.element(1_965_720), scroll])
                    b.setAttribute(group, kAXDescriptionAttribute as String, "트랙 콘텐츠")
                }
            }
            if profile == "foreign" { b.setAttribute(group, kAXDescriptionAttribute as String, "Other") }
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, group)
            f.routingRead = { element, attribute in
                if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                    f.builder.setAttribute(f.app, attribute, group)
                }
            }
            f.routingReadResult = { element, attribute in
                if CFEqual(element, group), ["AXValue", "AXSelectedText", "AXNumberOfCharacters",
                                             "AXInsertionPointLineNumber"].contains(attribute) {
                    return .failure(.init(raw: AXError.attributeUnsupported.rawValue))
                }
                return nil
            }
        }
        if fallback {
            let second = b.element(1_965_883)
            b.setRole(second, kAXDisclosureTriangleRole as String)
            b.setAttribute(second, kAXValueAttribute as String, NSNumber(value: 1))
            b.setChildren(second, [])
            b.setChildren(f.headers[1], [second])
            b.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
            b.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            b.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
            f.fault = "no_op"
            f.mixerSelection = { strip in
                let first = CFEqual(strip, f.strips[1])
                f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, first)
                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, !first)
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [strip])
                f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.2))
                return true
            }
        }
        f.selectionKeepsPassiveRailFocus = true
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let candidate = AccessibilityChannel.HeldSelectionAssociation(window: f.window, logic: f.logic(),
                expectedProject: nil, requiresProjectReference: false, allowsSelectedChildRailEntry: true,
                allowsMixerGroupEntry: true)
            if profile == "foreign" || profile == "stranger" {
                #expect(candidate == nil)
                return
            }
            let held = try #require(candidate)
            if fallback {
                let tracks = f.headers.indices.map { i -> TrackState in
                    var row = TrackState(id: i, name: i == 0 ? "Early" : "Late", type: .audio,
                        isSelected: i == 1, isStackHeader: true, stackCollapsed: false)
                    row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                        runtime: f.logic(), observedStackHeader: true, observedHeaders: f.headers)
                    return row
                }
                let strips = held.strips.enumerated().map { i, strip -> ChannelStripState in
                    var row = ChannelStripState(trackIndex: i)
                    row.name = CFEqual(strip, f.strips[1]) || profile == "duplicate" ? "Early" : "Late"
                    row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: strip, document: held.document)
                    return row
                }
                let before = SessionPopulationObservation.FreshPopulation(project: .init(name: "Session"),
                    tracks: tracks, strips: strips, fileTrackCount: 2, beganAt: Date(), endedAt: Date(), stable: true)
                let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                    allHeldHeaders: true, challengePopulation: before)
                #expect(held.effects.reason == nil)
                #expect(held.effects.restoration == "restored")
                if profile == "duplicate" {
                    #expect(pairs.isEmpty && f.mixerSelectionWrites.isEmpty)
                    return
                }
                #expect(pairs.count == 2)
                #expect(pairs.contains { CFEqual($0.track.header, f.headers[0]) && CFEqual($0.strip.strip, f.strips[1]) })
                #expect(f.scrollWrites == [0.8])
                var current = before
                current.tracks?[0].levelDB = "-3"
                #expect(held.restoredIdentityDifference(before, current) == nil)
                current.tracks?[0].name = "Renamed"
                #expect(held.restoredIdentityDifference(before, current) == "track_name[0]")
                current.tracks = Array(tracks.reversed())
                #expect(held.restoredIdentityDifference(before, current) == "track_owner[0]")
                current.tracks = tracks + [tracks[0]]
                #expect(held.restoredIdentityDifference(before, current) == "track_count")
                current = before
                current.strips = Array(strips.reversed())
                #expect(held.restoredIdentityDifference(before, current) == "strip_owner[0]")
                let other = SessionPopulationObservation.FreshPopulation(project: .init(name: "Other"),
                    tracks: tracks, strips: strips, fileTrackCount: 2, beganAt: Date(), endedAt: Date(), stable: true)
                #expect(held.restoredIdentityDifference(before, other) == "project")
                return
            }
            switch profile {
            case "document": b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///Other.logicx")
            case "selection":
                b.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
                b.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            case "child": b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
            default:
                let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
                #expect(pairs.count == 2)
                #expect(pairs.contains { CFEqual($0.track.header, f.headers[0]) && CFEqual($0.strip.strip, f.strips[1]) })
                #expect(held.effects.restoration == "restored")
                return
            }
            #expect(!held.permitsRead())
            #expect(f.selections.isEmpty)
        }
    }

    @Test("Duplicate names and a stack do not couple unrelated strip references", arguments: [false, true])
    func missingStripReferenceOnlyDropsItsOwnPair(closed: Bool) async throws {
        let f = try Fixture(fourTracks: true)
        let triangle = f.builder.element(1_965_880)
        f.builder.setRole(triangle, kAXDisclosureTriangleRole as String)
        f.builder.setAttribute(triangle, kAXValueAttribute as String, NSNumber(value: closed ? 0 : 1))
        f.builder.setChildren(triangle, [])
        f.builder.setChildren(f.headers[2], [triangle])
        let cache = StateCache()
        let body = try await inspect(f, cache: cache)
        let id = try #require(body["snapshot_id"] as? String)
        let retained = try #require(await cache.retainedInspection(id: id))
        let c = retained.capture
        do {
            let held = c.tracks[2].stackCollapsed == closed
            #expect(held)
        }
        #expect(Set(c.tracks.map(\.name)).count == 1)
        var refs = try #require(c.mixerReferences)
        let missing = try #require(refs[0])
        refs[0] = nil
        let result = SessionPopulationObservation.build(request: retained.request, capture: .init(
            before: c.before, after: c.after, projectEpoch: c.projectEpoch, project: c.project,
            tracks: c.tracks, tracksFetchedAt: c.tracksFetchedAt, channelStrips: c.channelStrips,
            mixerFetchedAt: c.mixerFetchedAt, fileTrackCount: c.fileTrackCount,
            projectFileNotBound: c.projectFileNotBound, requestedProjectMatches: c.requestedProjectMatches,
            referencesEnabled: c.referencesEnabled, targetSnapshot: c.targetSnapshot, issued: c.issued,
            projectIssuance: c.projectIssuance, beganAt: c.beganAt, endedAt: c.endedAt,
            freshPopulation: c.freshPopulation, mixerReferences: refs))
        let section = result.associations
        let rows = try #require(section.rows)
        #expect(Set(rows.map(\.trackIndex)) == [0, 2, 3])
        #expect(!rows.contains { $0.mixerStripRef == missing.rawValue })
        #expect(section.unresolved?.map(\.row) == [1])
        #expect(section.unresolved?.first?.reason == "mixer_strip_ref_unavailable")
    }

    @Test func explicitNavigationPublishesPhysicalPairsWithoutNameOrOrdinalJoin() async throws {
        let f = try Fixture()
        let body = try await inspect(f)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = try #require(section["rows"] as? [[String: Any]])
        let tracks = try #require((body["tracks"] as? [String: Any])?["rows"] as? [[String: Any]])
        let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2)
        for row in rows {
            let trackIndex = try #require(row["track_index"] as? Int)
            #expect(row["track_ref"] as? String == tracks[trackIndex]["track_ref"] as? String)
            #expect(row["mixer_strip_ref"] as? String == strips[1 - trackIndex]["mixer_strip_ref"] as? String)
            #expect(row["source"] as? String == "held_exclusive_selection_focus")
        }
        #expect(section["coverage"] as? String == "partial", "visible pairs are not whole-population proof")
        #expect(f.selections == [1, 0])
        let selected = try #require(f.builder.attributeValue(f.headers[0], kAXSelectedAttribute as String) as? Bool)
        #expect(selected)
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app, kAXFocusedUIElementAttribute as String,
            runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.strips[1]))
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test(arguments: ["healthy", "retained_focus", "own_landing", "foreign_editor", "foreign_held_strip",
                     "joint_landing", "foreign_joint_focus", "foreign_joint_child", "foreign_joint_document",
                     "foreign_joint_parent", "foreign_joint_unreadable", "child_landing",
                     "foreign_child_focus", "foreign_child_child", "foreign_child_document",
                     "foreign_child_parent", "foreign_child_unreadable"])
    func wholeInspectionKeepsOnlyItsOwnLateSelectionFocus(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true), b = f.builder
        f.useBulkReads = true
        let jointLanding = fault == "joint_landing" || fault.hasPrefix("foreign_joint_")
        let childLanding = fault == "child_landing" || fault.hasPrefix("foreign_child_")
        let delayedChild = jointLanding || childLanding
        for (index, header) in f.headers.enumerated() {
            b.setAttribute(header, kAXSelectedAttribute as String, index == 3)
        }
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[2])
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[2]])
        f.thirdRetainsPreviousFocus = fault == "retained_focus"
        f.routingSelection = { index in
            let source = index == 0 ? 1 : index == 1 ? 0 : index == 2 ? 3 : 2
            b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                [f.strips[delayedChild && index == 2 ? 0 : source]])
        }
        let inject = delayedChild || ["own_landing", "foreign_editor", "foreign_held_strip"].contains(fault)
        let foreign = b.element(1_965_799)
        b.setRole(foreign, kAXTextFieldRole as String)
        b.setAttribute(foreign, kAXWindowAttribute as String, f.window)
        f.routingRead = { element, attribute in
            guard inject, f.selections.last == 2 else { return }
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
               !f.lateAssociationFocusSampled {
                f.lateAssociationFocusSampled = true
                // Focus and, in the joint case, the selected-child relation
                // still reflect the preceding, completely held strip. The
                // child-only case already has this selection's actual focus.
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                    f.strips[childLanding ? 3 : 0])
            }
            if f.lateAssociationFocusSampled, !f.lateAssociationFocusLanded,
               CFEqual(element, f.scroll), attribute == kAXValueAttribute as String {
                f.lateAssociationFocusLanded = true
                let focus = fault == "own_landing" || delayedChild ? f.strips[3]
                    : fault == "foreign_held_strip" ? f.strips[1] : foreign
                b.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                    fault == "foreign_joint_focus" || fault == "foreign_child_focus" ? f.strips[1] : focus)
                if delayedChild {
                    b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                        [f.strips[fault == "foreign_joint_child" ? 0 : fault == "foreign_child_child" ? 1 : 3]])
                    if fault == "foreign_joint_document" || fault == "foreign_child_document" {
                        b.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    }
                    if fault == "foreign_joint_parent" || fault == "foreign_child_parent" {
                        b.setAttribute(f.strips[3], kAXParentAttribute as String, f.rail)
                    }
                }
            }
        }
        if fault == "foreign_joint_unreadable" || fault == "foreign_child_unreadable" {
            f.routingReadResult = { element, attribute in
                if f.lateAssociationFocusLanded, CFEqual(element, f.mixer),
                   attribute == kAXSelectedChildrenAttribute as String {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            }
        }
        let body = try await inspect(f)
        let effects = try #require(body["ui_effects"] as? [String: Any])
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        if inject {
            #expect(f.lateAssociationFocusSampled && f.lateAssociationFocusLanded,
                "Reach the target-2 focus sample and unchanged viewport boundary")
        }
        if fault.hasPrefix("foreign_") {
            #expect(rows.isEmpty)
            #expect(effects["restoration"] as? String != "restored")
            #expect(f.selections.last == 2, "A foreign focus must not grant another selection write")
        } else {
            #expect(rows.count == 4, "\(body)")
            #expect(effects["restoration"] as? String == "restored")
            #expect(f.selections == [0, 1, 2, 3])
            let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
                kAXFocusedUIElementAttribute as String, runtime: f.logic().ax))
            #expect(CFEqual(focus, f.strips[2]))
            #expect(b.attributeValue(f.scroll, kAXValueAttribute as String) as? Double == 0.8)
        }
    }

    @Test("Whole-project inspection observes all held headers, without a duplicate-name or ordinal join",
          arguments: [false, true])
    func wholeInspectionObservesEveryHeldHeader(shared: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.sharedThirdStrip = shared
        f.fault = "selection_scroll"
        let cache = StateCache(), registry = TargetRegistry()
        let body = try await inspect(f, cache: cache, registry: registry)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = try #require(section["rows"] as? [[String: Any]])
        let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 4)
        for (trackIndex, stripIndex) in [(0, 1), (1, 0), (2, shared ? 0 : 3), (3, 2)] {
            let row = try #require(rows.first { $0["track_index"] as? Int == trackIndex })
            #expect(row["mixer_strip_ref"] as? String == strips[stripIndex]["mixer_strip_ref"] as? String)
        }
        #expect(f.selections == (shared ? [1, 2, 0, 2, 3, 0] : [1, 2, 3, 0]))
        #expect(f.scrollWrites == [0.8])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        #expect(section["coverage"] as? String == "partial", "Held exposed headers still do not prove global population")
        if shared {
            let id = try #require(body["snapshot_id"] as? String)
            let retained = try #require(await cache.retainedInspection(id: id))
            let source = try #require(retained.capture.channelStrips[0].physicalBinding)
            let ref = try #require(retained.capture.mixerReference(at: 0))
            #expect(await cache.retainedMixerAssociation(reference: ref, source: source,
                snapshot: await registry.currentSnapshot) == nil,
                "Publishing observed aliases must not grant a scalar writer unique source-header custody")
        }
    }

    @Test("A transient viewport rebuild between owned selections is retried and restored")
    func transientViewportRebuildBetweenOwnedSelectionsIsRetried() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "transient_viewport_entry"

        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])

        #expect(f.transientViewportEntryObserved && f.transientViewportEntryInjected)
        #expect(rows.count == 4)
        #expect(f.selections == [1, 2, 3, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test("A transient viewport rebuild after the original selection inverse is retried")
    func transientViewportRebuildAfterOriginalSelectionInverseIsRetried() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "transient_post_inverse_viewport"

        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])

        #expect(f.postInverseViewportFailureInjected)
        #expect(rows.count == 4)
        #expect(f.selections == [1, 2, 3, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test("Hidden-view restoration renews only exact surviving header associations")
    func hiddenViewRestorationRenewsOnlyExactSurvivingHeaderAssociations() throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let runtime = f.logic()
        let hidden = f.builder.element(1_965_799)
        let disclosure = f.builder.element(1_965_798)
        let expandedHeaders = f.headers + [hidden]
        let exposure = AXTrackBinding.Exposure(
            header: f.headers[0], disclosure: disclosure, runtime: runtime,
            originalHeaders: f.headers, hiddenViewWindow: f.window)

        func track(_ index: Int, header: AXUIElement,
                   exposure: AXTrackBinding.Exposure?) -> TrackState {
            var row = TrackState(
                id: index, name: "Track \(index)", type: .audio,
                isMuted: nil, isSoloed: nil, isArmed: nil, isInputMonitoring: nil,
                color: nil, placeholder: nil, isStackHeader: false, stackCollapsed: nil)
            row.physicalBinding = .init(
                window: f.window, header: header, document: f.bundle.absoluteString,
                runtime: runtime, exposure: exposure, observedStackHeader: false,
                observedHeaders: exposure == nil ? f.headers : expandedHeaders)
            return row
        }
        func strip(_ index: Int) -> ChannelStripState {
            var row = ChannelStripState(trackIndex: index)
            row.physicalBinding = .init(
                window: f.window, mixer: f.mixer, strip: f.strips[index],
                document: f.bundle.absoluteString)
            return row
        }

        let expandedTracks = expandedHeaders.indices.map {
            track($0, header: expandedHeaders[$0], exposure: exposure)
        }
        let restoredTracks = f.headers.indices.map {
            track($0, header: f.headers[$0], exposure: nil)
        }
        let restoredStrips = f.strips.indices.map(strip)
        let renewedIndices = f.headers.indices.dropLast()
        let renewedPairs = renewedIndices.map { index in
            AccessibilityChannel.HeldSelectionAssociation.Pair(
                track: restoredTracks[index].physicalBinding!,
                strip: restoredStrips[index].physicalBinding!,
                source: "post_hide_selection_challenge")
        }
        exposure.end()

        let reconciled = try #require(AccessibilityChannel.reconciledHiddenViewAssociations(
            expandedTracks: expandedTracks,
            restoredTracks: restoredTracks, restoredStrips: restoredStrips,
            renewedPairs: renewedPairs))

        #expect(reconciled.pairs.count == renewedPairs.count,
                "All-held association collection is an exact partial observation")
        #expect(reconciled.tracks.count == expandedHeaders.count)
        #expect(reconciled.strips.count == restoredStrips.count)
        #expect(reconciled.tracks.last?.physicalBinding == nil,
                "The newly hidden row has no current identity after Hide View restoration")
        for index in renewedIndices {
            let binding = try #require(reconciled.tracks[index].physicalBinding)
            #expect(binding.matches(restoredTracks[index].physicalBinding!))
            #expect(reconciled.pairs[index].track.matches(
                restoredTracks[index].physicalBinding!))
            #expect(reconciled.pairs[index].source == "post_hide_selection_challenge")
        }
    }

    @Test("An original held focus may be restored without manufacturing an original-header association")
    func wholeInspectionRestoresRetainedFocusWithoutUsingInverseAsPairEvidence() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "restore_retains_held_focus"
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        let body = try await inspect(f)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = section["rows"] as? [[String: Any]] ?? []
        #expect(Set(rows.compactMap { $0["track_index"] as? Int }) == Set([1, 2, 3]),
            "Explicit focus restoration is cleanup, never evidence that the original header maps to that strip")
        #expect(f.selections == [1, 2, 3, 0])
        #expect(f.focusRestorationWrites.count == 1)
        let restoredFocus = try #require(f.focusRestorationWrites.first)
        #expect(CFEqual(restoredFocus, f.strips[1]))
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.strips[1]))
    }

    @Test("Held native custody avoids global strip reclassification and still stops the next Help after loss",
          arguments: ["none", "project", "editor", "transport", "retired"])
    func heldNativeCustodyPrecedesGlobalFocusClassification(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.useBulkReads = true
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        for (index, strip) in f.strips.enumerated() {
            f.builder.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
            let slot = f.builder.element(1_966_200 + index)
            f.builder.setRole(slot, kAXButtonRole as String)
            f.builder.setAttribute(slot, kAXDescriptionAttribute as String, "Audio Plug-in")
            f.builder.setAttribute(slot, kAXHelpAttribute as String, "Audio Effect slot. Insert an audio effect.")
            f.builder.setAttribute(slot, kAXPositionAttribute as String, axPoint(200 + CGFloat(index) * 70, 300))
            f.builder.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
            let children = f.builder.makeAXRuntime().children(strip)
            f.builder.setChildren(strip, children + [slot])
        }
        f.routingReadResult = { element, attribute in
            guard attribute == kAXHelpAttribute as String, AXHelpers.HelpReadGuard.current != nil else { return nil }
            if f.focusOrderFaultInjected { f.helpReadsAfterFocusOrderFault += 1 }
            do {
                f.guardedEntryHelpReads += 1
                if fault != "none", !f.focusOrderFaultInjected {
                    f.focusOrderFaultInjected = true
                    switch fault {
                    case "project":
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///different.logicx/")
                    case "editor":
                        let editor = f.builder.element(1_965_996)
                        f.builder.setRole(editor, kAXTextFieldRole as String)
                        f.builder.setAttribute(editor, kAXValueAttribute as String, "typing")
                        f.builder.setAttributeSettable(editor, kAXValueAttribute as String, true)
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                    case "transport":
                        f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
                    case "retired":
                        f.builder.setChildren(f.mixer, f.strips.filter { !CFEqual($0, f.strips[1]) })
                    default: Issue.record("unknown focus-order fault")
                    }
                }
            }
            return nil
        }
        let body = try await inspect(f, domains: ["tracks", "strips", "associations", "routing"],
                                     guardedPassiveFocus: true, scope: "selection")
        #expect(f.guardedEntryHelpReads > 0, "The actual guarded native Help reader must be reached")
        if fault == "none" {
            let section = try #require(body["associations"] as? [String: Any])
            let rows = try #require(section["rows"] as? [[String: Any]])
            #expect(rows.compactMap { $0["track_index"] as? Int } == [0])
            #expect(f.passiveFinalAppTupleReads > 0, "Fresh original-focus custody remains exercised")
            #expect(f.globalFocusClassificationsDuringHeldEntry == 0,
                    "A current held proof must precede the global hierarchy classifier")
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        } else {
            #expect(f.focusOrderFaultInjected)
            #expect(f.helpReadsAfterFocusOrderFault == 0)
            #expect(f.selections.isEmpty)
            #expect(body["associations"] == nil)
        }
    }

    @Test("Native-shaped passive focus guarding permits only the observed original-focus inverse",
          arguments: [false, true])
    func originalFocusInverseRenewsBeforeThePassiveEditingGuard(ackOnly: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "restore_retains_held_focus"
        f.focusRestorationAckOnly = ackOnly
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        for strip in f.strips {
            f.builder.setAttribute(strip, kAXInsertionPointLineNumberAttribute as String, 0)
        }
        let body = try await inspect(f, guardedPassiveFocus: true)
        #expect(f.focusRestorationWrites.count == 1)
        if ackOnly {
            #expect(body["associations"] == nil)
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
        } else {
            let section = try #require(body["associations"] as? [String: Any])
            let rows = section["rows"] as? [[String: Any]] ?? []
            #expect(Set(rows.compactMap { $0["track_index"] as? Int }) == Set([1, 2, 3]))
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        }
    }

    @Test("An ambiguous held focus does not erase independently observed pairs when baseline selection retains focus")
    func retainedBaselineFocusLeavesOnlyTheAmbiguousHeaderUnknown() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "restore_retains_held_focus"
        f.thirdRetainsPreviousFocus = true
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        let body = try await inspect(f, guardedPassiveFocus: true)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = section["rows"] as? [[String: Any]] ?? []
        #expect(Set(rows.compactMap { $0["track_index"] as? Int }) == Set([1, 3]))
        #expect(section["coverage"] as? String == "partial")
        #expect(f.selections == [1, 2, 0, 3, 0])
        #expect(f.focusRestorationWrites.count == 1)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test("Optional whole-held challenges leave deadline time for the original inverse and final population",
          arguments: [6, 11])
    func wholeHeldCollectionLeavesOwnedDeadlineTimeForRestoration(elapsedSeconds: Int) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let start = ContinuousClock.now
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                                            deadline: start.advanced(by: .seconds(20)))
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, collectionNow: {
                    start.advanced(by: f.selections.isEmpty ? .zero : .seconds(elapsedSeconds))
                })
            #expect(f.selections == [1, 0], "Stop optional challenges, not the still-owned inverse")
            #expect(pairs.count == 2, "Retain only the independently verified subset")
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("Requested native header is observed before optional peers within the unchanged collection reserve",
          arguments: ["owned", "foreign_document", "foreign_window", "missing_header", "unrequested_census_change"])
    func requestedNativeHeaderPrecedesOptionalCollection(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let start = ContinuousClock.now
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
            deadline: start.advanced(by: .seconds(20)))
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let target = AXTrackBinding.Binding(
                window: fault == "foreign_window" ? f.builder.element(965_991_001) : f.window,
                header: fault == "missing_header" ? f.builder.element(965_991_002) : f.headers[3],
                document: fault == "foreign_document" ? "file:///Foreign.logicx" : association.document,
                runtime: f.logic())
            if fault == "unrequested_census_change" {
                f.routingSelection = { index in
                    if index == 3 {
                        f.routingLateScopeInjected = true
                        f.builder.setChildren(f.rail, [f.headers[0], f.headers[1], f.headers[3]])
                    }
                }
            }
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, prioritizingHeader: target, collectionNow: {
                    start.advanced(by: f.selections.isEmpty ? .zero : .seconds(6))
                })
            if fault == "owned" {
                #expect(f.selections == [3, 0], "Spend optional collection time on the actual requested header first")
                #expect(pairs.count == 2)
                #expect(pairs.contains { CFEqual($0.track.header, target.header) })
                #expect(association.effects.restoration == "restored")
                #expect(association.headers.count == 4 && association.strips.count == 4,
                    "Prioritizing a challenge does not narrow complete ownership custody")
            } else {
                #expect(pairs.isEmpty, "A priority hint supplies no foreign or incomplete ownership authority")
                if fault == "unrequested_census_change" { #expect(f.routingLateScopeInjected) }
                else { #expect(f.selections.isEmpty) }
            }
        }
    }

    @Test("An explicit empty peer request settles its selected challenge before the original inverse")
    func emptyPeerRequestSettlesBeforeOriginalInverse() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.get_input_bus_verified"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            f.routingSelection = { index in
                if index == 0, f.selections.count > 1, !f.routingLateScopeInjected {
                    f.fault = "no_op"
                }
            }
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerHeaders: [], settlingSelectedChallenge: {
                    #expect(f.selections == [1], "Settle only the exact first challenge before its inverse")
                    f.routingLateScopeInjected = true
                })
            #expect(f.routingLateScopeInjected)
            #expect(f.selections == [1, 0], "Do not visit either unrequested peer")
            #expect(pairs.count == 2)
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("A retained passive rail focus does not consume the selected-child settlement reserve")
    func passiveRailFocusUsesTheReciprocalSelectedChildWithoutWaitingForFocusMovement() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.selectionKeepsPassiveRailFocus = true
        f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            let referenceDeadline = ContinuousClock.now.advanced(by: .milliseconds(700))
            let pairs = await association.observe(referenceIsCurrent: {
                ContinuousClock.now < referenceDeadline
            }, stoppingWhen: { false }, allHeldHeaders: true)
            #expect(f.selections == [1, 2, 3, 0])
            #expect(pairs.count == 4,
                "The exact reciprocal selected child is the association witness; unchanged owned rail focus is already settled")
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("Logic 13 falls back from a verified rail no-op to the exact held Mixer child and inverse")
    func mixerSelectedChildrenChallengesAfterRailAcknowledgesWithoutChangingSelection() async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            let headerIndex = stripIndex == 0 ? 1 : 0
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            #expect(f.selections == [1], "A verified rail no-op is not retried for the exact inverse")
            #expect(f.mixerSelectionWrites.count == 2)
            if f.mixerSelectionWrites.count == 2 {
                #expect(CFEqual(f.mixerSelectionWrites[0], f.strips[0]))
                #expect(CFEqual(f.mixerSelectionWrites[1], f.strips[1]))
            }
            #expect(pairs.count == 2)
            #expect(association.effects.restoration == "restored")
        }
    }

    /// Logic 13.0 (7801), Mixer in Tracks view: the rail setter is acknowledged
    /// and inert, and writing strip N as the Mixer's selected child selects
    /// header N. Before this ordering the third challenge re-tried strip 0, which
    /// was already header 0's strip, and the whole collection was refused.
    @Test("A held session pairs stacks and bracketed twins but cannot prove sharing without selection",
          arguments: ["tracks", "all", "all_reversed"])
    func passiveSessionPairs(profile: String) throws {
        let f = try Fixture(withViewport: true, trackCount: 32, extraMixerStrips: 1)
        configureTracksViewMixerOrder(f) { $0 }
        let names = f.headers.indices.map { i -> String in
            switch i {
            case 5, 6: return "Session 005"
            case 9: return "Session Outer"
            case 10: return "Session Inner"
            case 14, 15: return "Session Twin"
            default: return "Track \(i)"
            }
        }
        var labels = names
        labels.remove(at: 6)
        if profile == "all_reversed" { labels = [names[0]] + Array(labels.dropFirst().reversed()) }
        labels.insert("Session Room", at: 2)
        labels.append("Session Delay")
        for (i, name) in names.enumerated() {
            f.builder.setAttribute(f.headers[i], kAXTitleAttribute as String, name)
        }
        for (i, name) in labels.enumerated() {
            f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, name)
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            typealias Held = AccessibilityChannel.HeldSelectionAssociation
            let held = try #require(Held(window: f.window, logic: f.logic(),
                expectedProject: nil, requiresProjectReference: false))
            let tracks = f.headers.indices.map { i -> TrackState in
                let stack = i == 9 || i == 10
                var row = TrackState(id: i, name: names[i], type: .audio, isSelected: i == 0, isStackHeader: stack)
                row.selectionReadback = i == 0
                row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: stack, observedHeaders: f.headers)
                return row
            }
            let rows = f.strips.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.name = labels[i]
                row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: f.strips[i], document: held.document)
                return row
            }
            var population = SessionPopulationObservation.FreshPopulation(project: nil, tracks: tracks,
                strips: rows, fileTrackCount: 32, beganAt: Date(), endedAt: Date(), stable: true)
            let mode = profile == "tracks" ? "tracks" : "all"
            population.mixerPresentation = .init(mode: mode)
            let pairs = try #require(held.reportPairs(population))
            try #require(pairs.count == (profile == "all_reversed" ? 28 : 30))
            #expect(!pairs.contains { CFEqual($0.track.header, f.headers[5]) || CFEqual($0.track.header, f.headers[6]) })
            for i in [9, 10] {
                let index = try #require(labels.firstIndex(of: names[i]))
                #expect(pairs.contains { CFEqual($0.track.header, f.headers[i]) && CFEqual($0.strip.strip, f.strips[index]) })
            }
            let twins = pairs.filter { CFEqual($0.track.header, f.headers[14]) || CFEqual($0.track.header, f.headers[15]) }
            if profile == "all_reversed" {
                #expect(twins.isEmpty)
            } else {
                let indices = labels.indices.filter { labels[$0] == "Session Twin" }
                #expect(twins.map { $0.strip.strip }.elementsEqual(indices.map { f.strips[$0] }, by: { CFEqual($0, $1) }))
            }
            #expect(Held.reportMatches(headers: names, strips: labels, mode: mode, selected: 0, child: 1) == nil)
            population.stable = false
            #expect(held.reportPairs(population) == nil)
            #expect(f.selections.isEmpty && f.mixerSelectionWrites.isEmpty && f.scrollWrites.isEmpty)
        }
    }

    @Test("Registered All inspection distinguishes a track from a return with the same label",
          arguments: [0, 1], [false, true])
    func registeredAllDuplicate(selected: Int, hierarchy: Bool) async throws {
        let f = try Fixture(withViewport: true, trackCount: 6, extraMixerStrips: 24)
        defer { f.removeBundle() }
        let b = f.builder
        let host = b.element(2_012_001), bar = b.element(2_012_002), modes = b.element(2_012_003)
        let filters = b.element(2_012_004)
        for group in [host, bar, filters] { b.setRole(group, kAXGroupRole as String) }
        b.setRole(f.mixer, "AXLayoutArea")
        for node in [host, bar, f.mixer] {
            b.setAttribute(node, kAXDescriptionAttribute as String, AXLocalePolicy.mixerNamedElement.canonical)
        }
        b.setRole(modes, kAXRadioGroupRole as String)
        func control(_ id: Int, _ label: String, radio: Bool, on: Bool) -> AXUIElement {
            let node = b.element(id)
            b.setRole(node, radio ? kAXRadioButtonRole as String : kAXCheckBoxRole as String)
            b.setAttribute(node, kAXDescriptionAttribute as String, label)
            b.setAttribute(node, kAXValueAttribute as String, on ? 1 : 0)
            b.setChildren(node, [])
            return node
        }
        b.setChildren(modes, AccessibilityChannel.MixerView.modes.enumerated().map {
            control(2_012_010 + $0.offset, $0.element.label.canonical, radio: true, on: $0.element.key == "all")
        })
        b.setChildren(filters, AccessibilityChannel.MixerView.types.enumerated().map {
            control(2_012_020 + $0.offset, $0.element.label.canonical, radio: false, on: true)
        })
        b.setChildren(bar, [modes, filters])
        b.setChildren(host, [f.mixer, bar])
        b.setChildren(f.window, b.makeAXRuntime().children(f.window).map { CFEqual($0, f.mixer) ? host : $0 })
        // On the peer start the return comes first. Ordinal matching must fail.
        let owner = selected == 0 ? 0 : 10
        configureTracksViewMixerOrder(f) { index in
            if index == owner { return 0 }
            return (1..<6).contains(index) ? index : nil
        }
        let select = f.mixerSelection
        f.mixerSelection = { strip in
            if CFEqual(strip, f.strips[owner == 0 ? 10 : 0]) {
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [strip])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, strip)
                return true // The return moves the Mixer alone.
            }
            return select?(strip) ?? false
        }
        for i in f.headers.indices {
            b.setAttribute(f.headers[i], kAXTitleAttribute as String, "Track \(i)")
            b.setAttribute(f.headers[i], kAXSelectedAttribute as String, i == selected)
        }
        for i in f.strips.indices {
            b.setAttribute(b.element(f.nameFieldID(i)), kAXValueAttribute as String, "Track \(i == 10 ? 0 : i)")
        }
        b.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[selected]])
        b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[selected])
        let cache = StateCache()
        let domains = ["tracks", "strips", "associations"] + (hierarchy ? ["hierarchy"] : [])
        let body = try await inspect(f, cache: cache, domains: domains)
        let id = try #require(body["snapshot_id"] as? String)
        let retained = try #require(await cache.retainedInspection(id: id))
        #expect(retained.capture.freshPopulation?.mixerPresentation?.mode == "all")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
        try #require(rows.count == 6 && strips.count == 30)
        let ref = try #require(strips[owner]["mixer_strip_ref"] as? String)
        #expect(rows.first(where: { $0["track_index"] as? Int == 0 })?["mixer_strip_ref"] as? String == ref)
        #expect(!f.mixerSelectionWrites.isEmpty && f.selections.isEmpty)
        #expect(mixerSelectedChildIndex(f) == selected)
    }

    @Test("A partial inspection uses the Mixer, never twin order or an acknowledged rail write",
          arguments: ["twins", "shared", "shared_header", "three", "rail_only", "reserve", "output", "hidden", "ignored", "user", "inert", "inverse",
                      "write", "write_ignored", "write_selected", "write_cancel", "write_unread", "write_lost_regions",
                      "write_shared", "write_retry", "selected_duplicate", "header_first", "return_shared", "return_ignored"])
    func mixerReportChallenge(scenario: String) async throws {
        let names = scenario == "three" ? ["Anchor", "Twin", "Shared", "Shared", "Twin", "End", "Shared"] : scenario == "selected_duplicate" ? ["Anchor", "B", "C", "D", "E", "End"]
            : ["Anchor", "Twin", "Shared", (scenario == "write_shared" || scenario.hasPrefix("return_")) ? "Anchor" : "Shared", "Twin", "End"]
        let labels = scenario == "three" ? ["Anchor", "End", "Twin", "Shared", "Twin", "Master", "Out"] : scenario == "selected_duplicate" ? names + ["Anchor"] : ["Anchor", "End", "Twin", scenario == "inert" ? "Twin" : (scenario == "output" ? "Output" : "Shared"),
                      "Twin", ["output", "inert"].contains(scenario) ? "Shared" : (scenario == "hidden" ? "Hidden" : "Master")]
        let f = try Fixture(withViewport: true, trackCount: names.count, extraMixerStrips: labels.count - names.count)
        defer { f.removeBundle() }
        if scenario.hasPrefix("write"), scenario != "write_unread" {
            let content = f.builder.element(1_965_991)
            f.builder.setRole(content, kAXGroupRole as String)
            f.builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
            f.builder.setChildren(content, [])
            f.builder.setChildren(f.window, f.builder.makeAXRuntime().children(f.window) + [content])
        }
        let cancelled = SagaAbandonFlag()
        configureTracksViewMixerOrder(f) { index in
            if scenario == "selected_duplicate" { return index < names.count ? index : nil }
            switch index {
            case 0: return scenario.hasPrefix("return_") ? 3 : 0
            case 1: return 5
            case 2: return 4
            case 4: return 1
            case 3 where scenario != "output": return 2
            case 5 where scenario == "output" || scenario == "inert": return 2
            default: return nil
            }
        }
        if ["shared_header", "three", "rail_only"].contains(scenario) {
            f.routingSelection = { index in
                guard index == 3 || index == 6 || (scenario == "rail_only" && index == 0) else { return }
                for (i, h) in f.headers.enumerated() {
                    f.builder.setAttribute(h, kAXSelectedAttribute as String, i == index)
                }
                if scenario == "rail_only" { return }
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[3]])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[3])
            }
        }
        if scenario == "return_shared" {
            f.routingSelection = { index in
                guard index == 0 else { return }
                for (i, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, i == 0)
                }
            }
        }
        let landing = MixerLanding()
        let ordinary = f.mixerSelection
        f.mixerSelection = { strip in
            if ["ignored", "write_ignored"].contains(scenario) || (scenario == "inverse" && CFEqual(strip, f.strips[0])) { return true }
            if scenario == "write_lost_regions", CFEqual(strip, f.strips[1]) {
                f.builder.setAttribute(f.builder.element(1_965_991), kAXDescriptionAttribute as String, "Unrelated")
            }
            if scenario == "write_cancel", CFEqual(strip, f.strips[1]) {
                let landed = ordinary?(strip) ?? false
                cancelled.set(true)
                return landed
            }
            if scenario == "header_first", CFEqual(strip, f.strips[2]) {
                for (i, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, i == 4)
                }
                landing.schedule(after: .milliseconds(50)) { _ = ordinary?(f.strips[2]) }
                return true
            }
            if (scenario == "inert" && CFEqual(strip, f.strips[3]))
                || (scenario == "write_retry" && CFEqual(strip, f.strips[1])) {
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [strip])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, strip)
                return true
            }
            if scenario == "user", CFEqual(strip, f.strips[3]) { return ordinary?(f.strips[1]) ?? false }
            return ordinary?(strip) ?? false
        }
        for i in names.indices {
            f.builder.setAttribute(f.headers[i], kAXTitleAttribute as String, names[i])
            f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, labels[i])
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) }, cancellationRequested: { cancelled.value })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            if scenario == "header_first" { held.waitForMixerSelection = { landing.advance($0) } }
            let tracks = names.indices.map { i -> TrackState in
                var track = TrackState(id: i, name: names[i], type: .audio, isSelected: i == 0, isStackHeader: false)
                track.selectionReadback = i == 0
                track.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: false, observedHeaders: f.headers)
                return track
            }
            let rows = labels.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.name = labels[i]
                row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: f.strips[i], document: held.document)
                return row
            }
            let population = SessionPopulationObservation.FreshPopulation(project: nil, tracks: tracks, strips: rows,
                fileTrackCount: names.count, beganAt: Date(), endedAt: Date(), stable: true,
                mixerPresentation: .init(mode: scenario == "shared" ? "tracks" : "all"))
            if scenario.hasPrefix("return_") {
                let found = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                    allHeldHeaders: true, challengePopulation: population, reportCandidates: [1: [5]])
                #expect(mixerSelectedChildIndex(f) == 0)
                if scenario == "return_shared" {
                    #expect(held.effects.restoration == "restored")
                    #expect(selectedHeaders(f) == [true, false, false, false, false, false])
                } else {
                    #expect(found.isEmpty && held.effects.restoration != "restored")
                    #expect(selectedHeaders(f) == [false, false, false, true, false, false])
                }
                return
            }
            let passive = try #require(held.reportPairs(population, navigating: true, anchorsOnly: true))
            if scenario == "selected_duplicate" {
                #expect(passive.count == 5)
                let found = await held.completeReport(population, passive: passive,
                    referenceIsCurrent: { true }, stoppingWhen: { false })
                #expect(found.count == 6 && f.mixerSelectionWrites.count == 2)
                #expect(found.contains(where: { CFEqual($0.track.header, f.headers[0]) && CFEqual($0.strip.strip, f.strips[0]) }))
                return
            }
            if scenario == "write_shared" {
                let target = try #require(passive.last)
                let outcome = await AccessibilityChannel.proveMixerTarget(target, runtime: f.logic())
                #expect(outcome.pair == nil && f.mixerSelectionWrites.isEmpty)
                return
            }
            #expect(passive.count == 2)
            #expect(AccessibilityChannel.HeldSelectionAssociation.reportMatches(
                headers: names, strips: names, mode: "tracks", selected: 0, child: 0, anchorsOnly: true) == [0: 0, 5: 5])
            #expect(f.mixerSelectionWrites.isEmpty && f.selections.isEmpty)
            if scenario.hasPrefix("write") {
                let candidate = try #require(["write_selected", "write_retry"].contains(scenario) ? passive.first : passive.last)
                let outcome = await AccessibilityChannel.proveMixerTarget(candidate, runtime: f.logic())
                let proof = outcome.pair
                #expect(f.selections.isEmpty)
                #expect(mixerSelectedChildIndex(f) == 0)
                #expect(selectedHeaders(f) == [true, false, false, false, false, false])
                if scenario == "write_cancel" {
                    #expect(cancelled.value && proof == nil && f.mixerSelectionWrites.count == 2)
                    #expect(outcome.effects.restoration == "restored")
                } else if scenario == "write_lost_regions" {
                    #expect(proof == nil && f.mixerSelectionWrites.count == 2)
                    #expect(outcome.effects.restoration == "not_restored")
                } else if scenario == "write_unread" {
                    #expect(proof == nil && f.mixerSelectionWrites.isEmpty)
                } else if scenario == "write_ignored" {
                    #expect(proof == nil && f.mixerSelectionWrites.count == 1)
                } else {
                    let verified = try #require(proof)
                    #expect(verified.strip.matches(candidate.strip) && verified.track.matches(candidate.track))
                    #expect(f.mixerSelectionWrites.count == (scenario == "write_retry" ? 3 : 2))
                }
                return
            }
            if scenario == "reserve" {
                let start = ContinuousClock.now
                let context = OperationTraceContext(mutationGateAcquired: true, deadline: start.advanced(by: .seconds(30)))
                let found = await OperationTraceContext.$current.withValue(context) {
                    await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true,
                        challengePopulation: population, reportCandidates: [3: [2, 3]],
                        collectionNow: { f.mixerSelectionWrites.isEmpty ? start : start.advanced(by: .seconds(10)) })
                }
                #expect(found.count == 2 && f.selections.isEmpty)
                #expect(mixerSelectedChildIndex(f) == 0 && held.effects.restoration == "restored")
                return
            }
            let pairs = await held.completeReport(population, passive: passive,
                referenceIsCurrent: { true }, stoppingWhen: { false })
            if scenario == "rail_only" {
                #expect(f.selections == [3, 0] && pairs.count == 5)
                #expect(selectedHeaders(f) == [true, false, false, false, false, false])
                #expect(mixerSelectedChildIndex(f) == 0 && held.effects.restoration == "restored")
                return
            }
            if scenario == "three" {
                #expect(f.selections == [3, 6] && pairs.count == 7)
                #expect(pairs.filter { CFEqual($0.strip.strip, f.strips[3]) }.count == 3)
                #expect(mixerSelectedChildIndex(f) == 0 && held.effects.restoration == "restored")
                return
            }
            if scenario == "shared_header" {
                #expect(f.selections == [3])
                #expect(pairs.count == 6)
                #expect(pairs.contains { CFEqual($0.track.header, f.headers[3]) && CFEqual($0.strip.strip, f.strips[3]) && $0.source == "held_shared_channel" })
                #expect(mixerSelectedChildIndex(f) == 0 && held.effects.restoration == "restored")
                #expect(selectedHeaders(f) == [true, false, false, false, false, false])
                return
            }
            if pairs.contains(where: { CFEqual($0.track.header, f.headers[2]) }) {
                #expect(f.selections == [3])
            } else { #expect(f.selections.isEmpty) }
            if scenario == "inverse" {
                #expect(pairs.isEmpty && held.effects.reason != nil)
                #expect(mixerSelectedChildIndex(f) == 4)
                return
            }
            if scenario == "user" {
                #expect(pairs.isEmpty && f.mixerSelectionWrites.count == 2)
                #expect(mixerSelectedChildIndex(f) == 1)
                #expect(selectedHeaders(f) == [false, false, false, false, false, true])
                return
            }
            #expect(mixerSelectedChildIndex(f) == 0)
            #expect(selectedHeaders(f) == [true, false, false, false, false, false])
            if scenario == "ignored" {
                #expect(pairs.count == 2 && f.mixerSelectionWrites.count == 3)
                return
            }
            #expect(pairs.count == 5)
            #expect(pairs.contains(where: { CFEqual($0.track.header, f.headers[2]) }))
            #expect(!pairs.contains(where: { CFEqual($0.track.header, f.headers[3]) }))
            if scenario == "inert" {
                #expect(f.mixerSelectionWrites.filter({ CFEqual($0, f.strips[3]) }).count == 2)
            }
            let excluded = scenario == "output" ? 3 : 5
            if scenario != "inert" {
                #expect(!f.mixerSelectionWrites.contains(where: { CFEqual($0, f.strips[excluded]) }))
            }
            #expect(pairs.contains(where: { CFEqual($0.track.header, f.headers[4]) && CFEqual($0.strip.strip, f.strips[2]) }))
            #expect(pairs.contains(where: { CFEqual($0.track.header, f.headers[1]) && CFEqual($0.strip.strip, f.strips[4]) }))
            #expect(held.effects.restoration == "restored")
        }
    }

    @Test("A Mixer target is proven the same way in front of and behind another app",
          arguments: ["other", "selected", "wrong", "wrong_selected", "twin", "wrong_twin",
                      "census", "document", "front_changes", "keeps_focus",
                      "alias", "alias_selected", "alias_non_send", "wrong_alias"], [false, true])
    func mixerTargetProofInAnyAppOrder(scenario: String, behind: Bool) async throws {
        // Only a Logic behind another app may keep its focus on the old strip.
        if scenario == "keeps_focus", !behind { return }
        let names = ["Anchor", "B", scenario.hasSuffix("twin") ? "B" : "C", "D", "E", "End"]
        let f = try Fixture(withViewport: true, trackCount: names.count)
        defer { f.removeBundle() }
        let content = f.builder.element(1_965_991)
        f.builder.setRole(content, kAXGroupRole as String)
        f.builder.setAttribute(content, kAXDescriptionAttribute as String, "Tracks contents")
        f.builder.setChildren(content, [])
        f.builder.setChildren(f.window, f.builder.makeAXRuntime().children(f.window) + [content])
        for i in names.indices {
            f.builder.setAttribute(f.headers[i], kAXTitleAttribute as String, names[i])
            f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, names[i])
        }
        if scenario.contains("alias") {
            f.builder.setAttribute(f.headers[0], kAXTitleAttribute as String, "Secondary track")
        }
        configureTracksViewMixerOrder(f) { $0 }
        f.frontPID = behind ? 999 : 4242
        f.builder.setAttribute(f.app, kAXFrontmostAttribute as String, !behind)
        let ordinary = f.mixerSelection
        f.mixerSelection = { strip in
            let landed = ordinary?(strip) ?? false
            if scenario == "keeps_focus" {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
            }
            guard !CFEqual(strip, f.strips[0]) else { return landed }
            switch scenario {
            case "census": f.builder.setChildren(f.mixer, Array(f.strips.dropLast()))
            case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
            case "front_changes":
                f.frontPID = behind ? 4242 : 999
                f.builder.setAttribute(f.app, kAXFrontmostAttribute as String, behind)
            default: break
            }
            return landed
        }
        let track = scenario.hasSuffix("selected") ? 0 : 1
        let strip = scenario.hasPrefix("wrong") ? track + 1 : track
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_send_level_verified"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let pair = AccessibilityChannel.HeldSelectionAssociation.Pair(
                track: .init(window: f.window, header: f.headers[track], document: f.bundle.absoluteString, runtime: f.logic()),
                strip: .init(window: f.window, mixer: f.mixer, strip: f.strips[strip], document: f.bundle.absoluteString),
                source: "held_name_order")
            let outcome = await AccessibilityChannel.proveMixerTarget(pair, runtime: f.logic(),
                referencedSend: scenario != "alias_non_send")
            if scenario == "alias_selected" || scenario == "alias_non_send" {
                #expect(outcome.pair == nil && f.mixerSelectionWrites.isEmpty)
                #expect(outcome.effects.reason == "selected_strip_name_differs")
                return
            }
            #expect(f.selections.isEmpty)
            if ["census", "document"].contains(scenario) {
                #expect(outcome.pair == nil && outcome.effects.restoration == "not_restored")
                #expect(f.mixerSelectionWrites.count == 1, "A lost project or census gets no further selection write")
                return
            }
            if scenario.hasPrefix("wrong") {
                #expect(outcome.pair == nil)
            } else {
                let proven = try #require(outcome.pair)
                #expect(proven.track.matches(pair.track) && proven.strip.matches(pair.strip))
                #expect(outcome.effects.restoration == "restored")
            }
            #expect(f.mixerSelectionWrites.count == (scenario == "wrong_selected" ? 0 : 2))
            #expect(mixerSelectedChildIndex(f) == 0)
            #expect(selectedHeaders(f) == names.indices.map { $0 == 0 })
        }
    }

    func configureTracksViewMixerOrder(_ f: Fixture, headerForStrip: @escaping @Sendable (Int) -> Int?) {
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }),
                  let headerIndex = headerForStrip(stripIndex) else { return false }
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
    }

    func selectedHeaders(_ f: Fixture) -> [Bool?] {
        f.headers.map { f.builder.attributeValue($0, kAXSelectedAttribute as String) as? Bool }
    }

    @Test("After an inert rail write, only a positive held Mixer capability permits a selection",
          arguments: [true, false])
    func mixerSelectionCapabilitySettles(recovers: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        f.routingSettableRead = { element, attribute in
            guard CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String else { return }
            f.builder.setAttributeSettable(element, attribute, false)
            f.routingSettableRead = { current, key in
                if CFEqual(current, f.mixer), key == kAXSelectedChildrenAttribute as String {
                    f.builder.setAttributeSettable(current, key, recovers)
                }
            }
        }
        defer { f.routingSettableRead = nil }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            #expect(f.mixerSelectionWrites.count == (recovers ? 4 : 0))
            #expect(pairs.count == (recovers ? 4 : 0))
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    @Test("Inspector focus cannot supply the project Mixer or authorize a mismatched census",
          arguments: ["unchanged", "mismatch", "redrawn", "foreign"])
    func inspectorIsNotAssociationOwner(profile: String) async throws {
        let mismatch = profile == "mismatch"
        let f = try Fixture(withViewport: true, fourTracks: true)
        defer { f.removeBundle() }
        configureTracksViewMixerOrder(f) { $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let b = f.builder
            let pane = b.element(1_688_801), inspector = b.element(1_688_802), focus = b.element(1_688_803)
            b.setRole(pane, kAXGroupRole as String)
            b.setAttribute(pane, kAXDescriptionAttribute as String, "Mixer")
            b.setRole(f.mixer, kAXLayoutAreaRole as String)
            b.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            b.setChildren(pane, [f.mixer])
            b.setRole(inspector, kAXLayoutAreaRole as String)
            b.setRole(focus, kAXLayoutItemRole as String)
            b.setAttributeSettable(focus, kAXValueAttribute as String, false)
            b.setChildren(focus, [])
            b.setChildren(inspector, [focus])
            f.routingReadResult = { element, attribute in
                guard CFEqual(element, f.builder.element(1_688_803)),
                      [kAXValueAttribute, kAXSelectedTextAttribute, kAXNumberOfCharactersAttribute,
                       kAXInsertionPointLineNumberAttribute].contains(where: { $0 as String == attribute })
                else { return nil }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            defer { f.routingReadResult = nil }
            b.setChildren(f.window, [f.rail, inspector, pane, b.element(1_965_720), f.scroll])
            b.setAttribute(f.app, kAXFocusedUIElementAttribute as String, focus)
            let select = try #require(f.mixerSelection)
            f.mixerSelection = { candidate in
                guard select(candidate) else { return false }
                if (profile == "redrawn" || profile == "foreign"), CFEqual(candidate, f.strips[2]) {
                    Issue1688RecreatedStripIdentityTests.recreate(f, strip: 2, id: 1_688_910,
                        name: profile == "redrawn" ? "Take 2" : "Foreign")
                    f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.recreatedStrips[2]!])
                }
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.builder.element(1_688_803))
                return true
            }
            let tracks = f.headers.indices.map { i -> TrackState in
                b.setFrame(f.strips[i], x: CGFloat(i) * 100, y: 50, width: 100, height: 300)
                let name = "Take \(i)"
                b.setAttribute(f.headers[i], kAXTitleAttribute as String, name)
                b.setAttribute(b.element(f.nameFieldID(i)), kAXValueAttribute as String, name)
                return TrackState(id: i, name: name, type: .audio, isSelected: i == 0, isStackHeader: false)
            }
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true))
            #expect(CFEqual(held.mixer, f.mixer))
            #expect(held.strips.elementsEqual(f.strips, by: { CFEqual($0, $1) }))
            let boundTracks = tracks.enumerated().map { i, track -> TrackState in
                var row = track
                row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: false, observedHeaders: f.headers)
                return row
            }
            let rows = f.strips.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.physicalBinding = .init(window: f.window, mixer: f.mixer,
                    strip: mismatch && i == 1 ? focus : f.strips[i], document: held.document)
                row.name = tracks[i].name
                return row
            }
            // A write renews a strip it already holds. With the Inspector focused every send change was refused
            // here (13.0.1, 2026-12-28), although the inspection before it had read the same view.
            let renewed = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true, retainedMixerSource: rows[0].physicalBinding))
            #expect(CFEqual(renewed.mixer, f.mixer))
            b.setChildren(inspector, [focus, b.element(1_688_804)])
            b.setRole(b.element(1_688_804), kAXLayoutItemRole as String)
            #expect(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true, retainedMixerSource: rows[0].physicalBinding) == nil)
            b.setChildren(inspector, [focus])
            let population = SessionPopulationObservation.FreshPopulation(project: nil, tracks: boundTracks,
                strips: rows, fileTrackCount: 4, beganAt: Date(), endedAt: Date(), stable: true)
            var ordered = population
            ordered.mixerPresentation = .init(mode: "tracks")
            for i in boundTracks.indices { ordered.tracks?[i].selectionReadback = i == 0 }
            #expect(held.orderedPairs(ordered)?.count == (mismatch ? nil : 4))
            ordered.strips?[2].name = tracks[1].name
            #expect(held.orderedPairs(ordered) == nil)
            ordered.strips = Array(rows.reversed())
            #expect(held.orderedPairs(ordered) == nil)
            #expect(f.mixerSelectionWrites.isEmpty && f.selections.isEmpty)
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, challengePopulation: population)
            #expect(f.selections.isEmpty)
            if mismatch {
                #expect(pairs.isEmpty)
                #expect(held.effects.reason == "association_wrong_owner")
                #expect(f.mixerSelectionWrites.isEmpty)
            } else if profile == "foreign" {
                #expect(f.recreatedStrips[2] != nil)
                #expect(pairs.isEmpty)
                #expect(held.effects.reason != nil)
            } else {
                #expect(pairs.count == 4)
                #expect(f.mixerSelectionWrites.count == 4)
                #expect(held.effects.restoration == "restored")
            }
        }
    }

    @Test("A uniquely proposed held Mixer can be challenged before an inert rail gesture removes capability")
    func mixerBeforeInertRail() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        defer { f.removeBundle() }
        configureTracksViewMixerOrder(f) { $0 }
        for i in f.headers.indices {
            f.builder.setAttribute(f.headers[i], kAXTitleAttribute as String, "Take \(i)")
            f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, "Take \(i)")
        }
        f.routingSettableRead = { element, key in
            if CFEqual(element, f.mixer), key == kAXSelectedChildrenAttribute as String {
                f.builder.setAttributeSettable(element, key, f.selections.isEmpty)
            }
        }
        defer { f.routingSettableRead = nil }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let tracks = f.headers.indices.map { i -> TrackState in
                var row = TrackState(id: i, name: "Take \(i)", type: .audio, isSelected: i == 0, isStackHeader: false)
                row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: false, observedHeaders: f.headers)
                return row
            }
            let strips = f.strips.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.name = "Take \(i)"
                row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: f.strips[i], document: held.document)
                return row
            }
            let population = SessionPopulationObservation.FreshPopulation(project: nil, tracks: tracks,
                strips: strips, fileTrackCount: 4, beganAt: Date(), endedAt: Date(), stable: true)
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, challengePopulation: population)
            #expect(f.selections.isEmpty)
            #expect(f.mixerSelectionWrites.count == 4)
            #expect(pairs.count == 4)
            #expect(held.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    @Test("Logic 13 Tracks-view Mixer fallback challenges unclaimed strips before strips already paired")
    func mixerFallbackPrefersStripsNotAlreadyObservedForAnotherHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            #expect(f.selections == [1], "The inert rail setter is proven once, then not retried")
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 2, 3, 0], "One write per challenge, then the exact original inverse")
            #expect(pairs.count == 4)
            for index in f.headers.indices {
                #expect(pairs.filter { CFEqual($0.track.header, f.headers[index]) && CFEqual($0.strip.strip, f.strips[index]) }.count == 1)
            }
            #expect(association.effects.reason == nil)
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    /// #971, 13.0.1, 12-28: Mixer order is not track order. With nothing nominated, the first
    /// free strip belonged to another header and the challenge failed. A unique name picks the
    /// strip to try; the reciprocal header/child readback still decides each pair.
    @Test("Logic 13 Tracks-view Mixer fallback first tries the strip that carries the header's unique name",
          arguments: [true, false])
    func mixerFallbackTriesTheUniquelyNamedStrip(unique: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let owner = [0, 2, 3, 1]
        configureTracksViewMixerOrder(f) { owner[$0] }
        for strip in f.strips.indices {
            let name = unique ? "Take \(owner[strip])" : (owner[strip] < 2 ? "Twin" : "Take \(owner[strip])")
            f.builder.setAttribute(f.headers[owner[strip]], kAXTitleAttribute as String, name)
            f.builder.setAttribute(f.builder.element(f.nameFieldID(strip)), kAXValueAttribute as String, name)
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            if unique {
                #expect(written == [3, 1, 2, 0], "One named write per challenge, then the exact original inverse")
                #expect(pairs.count == 4)
                for strip in f.strips.indices {
                    #expect(pairs.filter { CFEqual($0.track.header, f.headers[owner[strip]])
                        && CFEqual($0.strip.strip, f.strips[strip]) }.count == 1)
                }
                #expect(association.effects.reason == nil)
            } else {
                // A repeated name nominates nothing: the old first free strip selects header 2, not 1.
                #expect(written == [1, 0], "The refused challenge makes one write, then the exact original inverse")
                #expect(pairs.isEmpty)
                #expect(association.effects.reason == "association_selection_unverified")
            }
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    /// #971, 13.0.1, 12-28: name + Send + new-Aux Output. The verified Send drew the source strip
    /// again, and the Send receipt, the Output before-read and the name's undo still held the
    /// retired strip. Each later step continues from the renewal of exactly the source it holds.
    @Test("A later repair step continues from the Send's renewal of its held source, and only from that")
    func laterStepContinuesFromTheVerifiedSendRenewal() throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "project.apply_session_repair"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let logic = f.logic()
            let scope = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: logic, expectedProject: nil, requiresProjectReference: false))
            typealias Pair = AccessibilityChannel.HeldSelectionAssociation.Pair
            func binding(_ strip: AXUIElement) -> AXMixerStripBinding.Binding {
                .init(window: f.window, mixer: f.mixer, strip: strip, document: scope.document)
            }
            func track(_ header: Int) -> AXTrackBinding.Binding {
                .init(window: f.window, header: f.headers[header], document: scope.document, runtime: logic)
            }
            func renewal(_ from: Pair, to strip: AXUIElement) -> AccessibilityChannel.OriginalHeaderSourceRenewal {
                .init(pair: .init(track: from.track, strip: binding(strip)), index: 1,
                      original: from.strip, originalTrack: from.track, observation: scope)
            }
            let captured = Pair(track: track(1), strip: binding(f.strips[1]))
            let drawn = f.builder.element(1_971_501), restored = f.builder.element(1_971_502)
            let forward = renewal(captured, to: drawn)
            // The captured strip is retired: the old comparison with the captured pair refused here.
            #expect(!forward.pair.strip.matches(captured.strip))
            let held = try #require(ApprovedSessionRepair.continuedSource(captured, by: forward))
            #expect(CFEqual(held.strip.strip, drawn) && held.track.matches(captured.track))
            // The Send's after-read sees the same renewal once it is held.
            #expect(ApprovedSessionRepair.continuedSource(held, by: forward) != nil)
            // The Send's undo draws the strip again; the name's undo starts from there.
            let inverse = renewal(held, to: restored)
            let handedOn = ApprovedSessionRepair.continuedSource(held, by: inverse).map { CFEqual($0.strip.strip, restored) } ?? false
            #expect(handedOn)
            // A renewal of a strip no longer held, or of another header, hands on nothing.
            #expect(ApprovedSessionRepair.continuedSource(.init(track: track(1), strip: binding(restored)), by: forward) == nil)
            let foreign = renewal(Pair(track: track(2), strip: binding(f.strips[2])), to: drawn)
            #expect(ApprovedSessionRepair.continuedSource(captured, by: foreign) == nil)
        }
    }

    /// The hand-over after a verified Send does not depend on a name goal: a Send + Output plan
    /// without a rename carries the Output footprint (`held`) on to the Send's renewal as well.
    @Test("A Send + Output plan without a name carries its Output source on to the Send's renewal")
    func sendThenOutputWithoutANameFollowsTheSendRenewal() throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "project.apply_session_repair"))
        defer { gate.release(claim) }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let logic = f.logic()
            let scope = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: logic, expectedProject: nil, requiresProjectReference: false))
            let track = AXTrackBinding.Binding(window: f.window, header: f.headers[1], document: scope.document, runtime: logic)
            func binding(_ strip: AXUIElement) -> AXMixerStripBinding.Binding {
                .init(window: f.window, mixer: f.mixer, strip: strip, document: scope.document)
            }
            let output = AccessibilityChannel.HeldSelectionAssociation.Pair(track: track, strip: binding(f.strips[1]))
            let drawn = f.builder.element(1_971_511), restored = f.builder.element(1_971_512)
            let send = AccessibilityChannel.OriginalHeaderSourceRenewal(pair: .init(track: track, strip: binding(drawn)),
                index: 1, original: output.strip, originalTrack: track, observation: scope)
            let next = try #require(ApprovedSessionRepair.laterStepSource(held: output, outputFirst: false, by: send))
            #expect(CFEqual(next.strip.strip, drawn), "the Output step routes from the strip the Send drew")
            let undo = AccessibilityChannel.OriginalHeaderSourceRenewal(pair: .init(track: track, strip: binding(restored)),
                index: 1, original: next.strip, originalTrack: track, observation: scope)
            let followed = ApprovedSessionRepair.laterStepSource(held: next, outputFirst: false, by: undo)
                .map { CFEqual($0.strip.strip, restored) } ?? false
            #expect(followed, "the Output undo follows the Send undo")
            #expect(ApprovedSessionRepair.laterStepSource(held: output, outputFirst: false, by: undo) == nil,
                    "the undo of a strip no longer held hands on nothing")
            #expect(ApprovedSessionRepair.laterStepSource(held: nil, outputFirst: false, by: send) == nil,
                    "a plan without an Output footprint has nothing to carry on")
            #expect(ApprovedSessionRepair.laterStepSource(held: output, outputFirst: true, by: send) == nil,
                    "an Output that ran first takes the Send reading over at its own after-read")
        }
    }

    /// The setter and the poll run serially. Advance the second host turn only
    /// by the delays the poll actually requested, including during restoration.
    private final class MixerLanding: @unchecked Sendable {
        private var remaining = Duration.zero
        private var pending: (@Sendable () -> Void)?

        func schedule(after delay: Duration, _ apply: @escaping @Sendable () -> Void) {
            #expect(pending == nil, "A second write preceded the first landing")
            remaining = delay
            pending = apply
        }

        func advance(_ delay: Duration) {
            guard let apply = pending else { return }
            remaining -= delay
            guard remaining <= .zero else { return }
            pending = nil
            apply()
        }
    }

    /// The Mixer write lands in two host turns: `first` immediately, the rest of
    /// header/child/focus after `delay`. Logic 13 was observed to leave the
    /// selection on a challenge header when the loop read the first turn alone.
    private func configureTwoTurnMixerLanding(_ f: Fixture, headerFirst: Bool, landing: MixerLanding) {
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            func selectHeader() {
                for (index, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, index == stripIndex)
                }
            }
            if headerFirst { selectHeader() } else {
                selectHeader()
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            }
            landing.schedule(after: .milliseconds(50)) {
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[stripIndex]])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[stripIndex])
            }
            return true
        }
    }

    @Test("A Mixer challenge whose header lands before its selected child settles instead of dropping custody",
          arguments: [true, false])
    func mixerFallbackSettlesATwoTurnLanding(headerFirst: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let landing = MixerLanding()
        configureTwoTurnMixerLanding(f, headerFirst: headerFirst, landing: landing)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            association.waitForMixerSelection = { landing.advance($0) }
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 2, 3, 0], "Settling adds no write")
            #expect(pairs.count == 4)
            #expect(association.effects.reason == nil)
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    /// Measured on Logic 13.0 (7801): the Mixer's selected child and focus land
    /// first, the header selection follows by up to 46 ms. A reader that samples
    /// the header and then the child can see the new child under the old header.
    private func configureChildFirstLanding(_ f: Fixture, headerLag: Duration, landing: MixerLanding) {
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[0]])
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            landing.schedule(after: headerLag) {
                for (index, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, index == stripIndex)
                }
            }
            return true
        }
    }

    @Test("A Mixer challenge whose selected child lands before its header keeps custody and restores the original")
    func mixerFallbackSettlesAChildThatLandsBeforeItsHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let landing = MixerLanding()
        configureChildFirstLanding(f, headerLag: .milliseconds(60), landing: landing)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            association.waitForMixerSelection = { landing.advance($0) }
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            // Let any write that is still in flight land before the final readback.
            landing.advance(.milliseconds(200))
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 2, 3, 0], "Settling adds no write")
            #expect(pairs.count == 4)
            #expect(association.effects.reason == nil)
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false], "The original selection is back after every late landing")
        }
    }

    @Test("An unclaimed Mixer candidate landing on an already paired header still refuses every pair")
    func mixerFallbackOrderingDoesNotTurnAnOrdinalIntoAPair() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        // Strip 3 selects header 1, which strip 1 already selected (for example a
        // second track on one channel strip); header 3 has no strip of its own.
        configureTracksViewMixerOrder(f) { $0 == 3 ? 1 : $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 2, 3, 0], "The refused challenge makes exactly one write, then the exact original inverse")
            #expect(pairs.isEmpty)
            #expect(association.effects.reason == "association_selection_unverified")
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
        }
    }

    @Test("All view retains the reciprocal rail walk with equal labels and with one usable hint",
          arguments: [0, 26])
    func allViewEqualNamesKeepWholePopulation(extra: Int) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true, extraMixerStrips: extra)
        defer { f.removeBundle() }
        f.enableControlSelection()
        f.fault = "selection_scroll"
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let tracks = f.headers.indices.map { i -> TrackState in
                var row = TrackState(id: i, name: extra > 0 && i == 1 ? "Unique" : "Duplicate",
                    type: .audio, isSelected: i == 0, isStackHeader: false)
                row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: false, observedHeaders: f.headers)
                return row
            }
            let strips = f.strips.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.name = extra > 0 && i == 0 ? "Unique" : "Duplicate"
                row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: f.strips[i], document: held.document)
                return row
            }
            let population = SessionPopulationObservation.FreshPopulation(project: nil, tracks: tracks,
                strips: strips, fileTrackCount: 4, beganAt: Date(), endedAt: Date(), stable: true,
                mixerPresentation: .init(mode: "all"))
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, challengePopulation: population)
            #expect(f.selections == [1, 2, 3, 0])
            #expect(f.mixerSelectionWrites.isEmpty)
            #expect(pairs.count == 4)
            for (header, strip) in [1, 0, 3, 2].enumerated() {
                #expect(pairs.contains(where: {
                    CFEqual($0.track.header, f.headers[header]) && CFEqual($0.strip.strip, f.strips[strip])
                }))
            }
            #expect(f.scrollWrites == [0.8])
            #expect(selectedHeaders(f) == [true, false, false, false])
            #expect(mixerSelectedChildIndex(f) == 1)
        }
    }

    @Test("All view probes only unique candidates and fences physical references across both reads",
          arguments: ["restored", "duplicate", "duplicate_return", "wrong_header", "scroll_refused", "moved", "no_hint", "one_hint", "expanded_parent", "routing_renewal"])
    func allViewThirtyStrips(profile: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true, extraMixerStrips: 26)
        defer { f.removeBundle() }
        let order = [0, 1, 13, 6]
        if profile == "expanded_parent" {
            let arrow = f.builder.element(1_965_880)
            f.builder.setRole(arrow, kAXDisclosureTriangleRole as String)
            f.builder.setAttribute(arrow, kAXValueAttribute as String, NSNumber(value: 1))
            f.builder.setChildren(arrow, [])
            f.builder.setChildren(f.headers[2], [arrow])
        }
        configureTracksViewMixerOrder(f) { strip in
            if profile == "wrong_header", strip == 13 { return 3 }
            return order.firstIndex(of: strip)
        }
        let land = f.mixerSelection
        f.mixerSelection = { candidate in
            f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.2))
            if profile == "scroll_refused" {
                f.builder.setAttributeSettable(f.scroll, kAXValueAttribute as String, false)
            }
            let landed = land?(candidate) ?? false
            if profile == "expanded_parent", CFEqual(candidate, f.strips[6]) {
                // Logic retained the preceding audio header alongside the member.
                f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
            }
            return landed
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let tracks = f.headers.indices.map { i -> TrackState in
                var row = TrackState(id: i, name: "Track \(i)", type: .audio, isSelected: i == 0, isStackHeader: false)
                if profile == "expanded_parent", i == 2 {
                    row.isStackHeader = true
                    row.stackCollapsed = false
                }
                row.physicalBinding = .init(window: f.window, header: f.headers[i], document: held.document,
                    runtime: f.logic(), observedStackHeader: row.isStackHeader == true, observedHeaders: f.headers)
                return row
            }
            let strips = f.strips.indices.map { i -> ChannelStripState in
                var row = ChannelStripState(trackIndex: i)
                row.name = order.firstIndex(of: i).map { tracks[$0].name } ?? "Bus \(i)"
                if profile == "duplicate" && i == 2 { row.name = tracks[2].name }
                if profile == "duplicate_return" {
                    if i == 2 {
                        row.name = tracks[2].name
                        row.inputObservation = .init(state: .observedSource, source: "Bus 3")
                    }
                    if i == 13 { row.inputObservation = .init(state: .noSlot, source: nil) }
                }
                if profile == "no_hint" || (profile == "one_hint" && i != 1) { row.name = "Duplicate" }
                row.physicalBinding = .init(window: f.window, mixer: f.mixer, strip: f.strips[i], document: held.document)
                return row
            }
            let before = SessionPopulationObservation.FreshPopulation(
                project: .init(name: "Selection fixture", filePath: f.bundle.path),
                tracks: tracks, strips: strips, fileTrackCount: 4, beganAt: Date(), endedAt: Date(),
                stable: true, mixerPresentation: .init(mode: "all"))
            if profile == "routing_renewal" {
                let header = try #require(tracks[2].physicalBinding)
                var retired = before
                retired.strips?[13].physicalBinding = .init(window: f.window, mixer: f.mixer,
                    strip: f.builder.element(1_965_889), document: held.document)
                for i in strips.indices {
                    let name = try #require(strips[i].name)
                    f.builder.setAttribute(f.builder.element(f.nameFieldID(i)), kAXValueAttribute as String, name)
                }
                held.nominateRoutingCandidates(from: retired)
                let renewed = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                    allHeldHeaders: true, prioritizingHeader: header, observingPeerHeaders: [header])
                #expect(f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 } == [13, 0])
                #expect(renewed.contains { $0.track.matches(header) && CFEqual($0.strip.strip, f.strips[13]) })
                #expect(held.effects.restoration == "restored")
                return
            }
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, challengePopulation: before)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(selectedHeaders(f) == [true, false, false, false])
            #expect(mixerSelectedChildIndex(f) == 0)
            #expect(focusedStripIndex(f) == 0)
            if profile == "expanded_parent" {
                #expect(written == [1, 13, 0])
                #expect(pairs.count == 3)
                #expect(held.effects.restoration == "restored")
            } else if profile == "no_hint" || profile == "one_hint" {
                #expect(written == (profile == "no_hint" ? [] : [1, 0]))
                #expect(pairs.count == (profile == "no_hint" ? 0 : 2))
            } else if profile == "scroll_refused" || profile == "wrong_header" {
                #expect(pairs.isEmpty)
                #expect(held.effects.reason != nil)
                #expect(held.permitsIndependentStripReadback())
                #expect(held.effects.restoration == (profile == "scroll_refused" ? "not_restored" : "restored"))
            } else {
                #expect(written == (profile == "duplicate" ? [1, 6, 0] : [1, 13, 6, 0]))
                #expect(pairs.count == (profile == "duplicate" ? 3 : 4))
                for pair in pairs {
                    let index = try #require(f.headers.firstIndex { CFEqual($0, pair.track.header) })
                    #expect(CFEqual(pair.strip.strip, f.strips[order[index]]))
                }
                #expect(held.effects.restoration == "restored")
                #expect(f.scrollWrites == [0.8])
            }
            var after = before
            after.uiEffects = held.effects
            after.selectionAssociations = pairs
            if profile == "moved" {
                // Leave all values unchanged, exchange only physical owners.
                after.strips?[2].physicalBinding = strips[3].physicalBinding
                after.strips?[3].physicalBinding = strips[2].physicalBinding
                #expect(held.restoredIdentityDifference(before, after) == "strip_owner[2]")
            }
            after.stable = held.restoredIdentityDifference(before, after) == nil
            #expect((profile != "moved") ? after.stable : !after.stable)
            let cache = StateCache()
            let boundary = await cache.captureBoundary(watching: SessionPopulationObservation.watchedSections)
            let accepted = try #require(await cache.acceptFreshPopulation(after, ifCurrent: boundary, stoppingWhen: { false }))
            let capture = await SessionPopulationObservation.capture(cache: cache, targetRegistry: TargetRegistry(),
                fileReader: .unavailable, accepted: accepted)
            let refs = strips.indices.compactMap { capture.mixerReference(at: $0)?.rawValue }
            #expect(Set(refs).count == (profile == "moved" ? 0 : 30))
            if profile == "restored" {
                var repeated = before
                repeated.strips?[3].physicalBinding = strips[2].physicalBinding
                let fresh = await cache.captureBoundary(watching: SessionPopulationObservation.watchedSections)
                let duplicate = try #require(await cache.acceptFreshPopulation(repeated, ifCurrent: fresh, stoppingWhen: { false }))
                let reading = await SessionPopulationObservation.capture(cache: cache, targetRegistry: TargetRegistry(),
                    fileReader: .unavailable, accepted: duplicate)
                let rows = SessionPopulationObservation.build(request: .init(), capture: reading).strips.rows
                #expect(rows.count == 30)
                #expect(rows.compactMap(\.mixerStripRef).count == 28)
                #expect(rows.compactMap(\.reason) == ["physical_binding_nonunique", "physical_binding_nonunique"])
            }
        }
    }

    func mixerSelectedChildIndex(_ f: Fixture) -> Int? {
        guard let selected = f.builder.attributeValue(f.mixer, kAXSelectedChildrenAttribute as String) as? [AXUIElement],
              selected.count == 1 else { return nil }
        return f.strips.firstIndex { CFEqual($0, selected[0]) }
    }

    func focusedStripIndex(_ f: Fixture) -> Int? {
        guard let focus = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String) else { return nil }
        return f.strips.firstIndex { CFEqual($0, focus as! AXUIElement) }
    }

    @Test("A refused challenge that selects the original header still restores the original Mixer child and focus")
    func mixerFallbackRestoresTheOriginalChildWhenAChallengeSelectsTheOriginalHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        // Strip 2 selects header 0, the header that was selected when the request
        // started, while its selected child and focus are strip 2.
        configureTracksViewMixerOrder(f) { $0 == 2 ? 0 : $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 2, 0], "The exact original child is written back although the header already matches")
            #expect(pairs.isEmpty)
            #expect(association.effects.reason == "association_selection_unverified")
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
            #expect(mixerSelectedChildIndex(f) == 0, "The Mixer's selected child is the original strip")
            #expect(focusedStripIndex(f) == 0, "Focus is the original strip")
        }
    }

    @Test("A refused narrow challenge that selects the original header still restores the original Mixer child and focus")
    func narrowMixerFallbackRestoresTheOriginalChildWhenTheChallengeSelectsTheOriginalHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        // Strip 1 selects header 0, the header selected when the request started.
        configureTracksViewMixerOrder(f) { $0 == 1 ? 0 : $0 }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let challenged = AXTrackBinding.Binding(window: f.window, header: f.headers[1],
                document: association.document, runtime: runtime, observedStackHeader: false,
                observedHeaders: association.headers)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                narrowChallengeHeaders: [challenged])
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [1, 0], "The exact original child is written back although the header already matches")
            #expect(pairs.isEmpty)
            #expect(association.effects.restoration == "restored")
            #expect(selectedHeaders(f) == [true, false, false, false])
            #expect(mixerSelectedChildIndex(f) == 0, "The Mixer's selected child is the original strip")
            #expect(focusedStripIndex(f) == 0, "Focus is the original strip")
        }
    }

    final class ForeignFocusProbe: @unchecked Sendable {
        var foreignReads = 0
        var landed = false
    }

    @Test("A foreign focus read after the Mixer write retires custody instead of adopting a user's scroll")
    func mixerFallbackRefusesAForeignFocusInsteadOfAdoptingAScroll() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        let foreign = f.builder.element(1_965_901)
        f.builder.setRole(foreign, kAXTextFieldRole as String)
        let probe = ForeignFocusProbe()
        // The write selects header, child and a different control in the same window
        // takes focus; the user scrolls the Tracks area meanwhile. Focus reaches
        // the strip only after three foreign reads.
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == stripIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
            f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.4))
            f.routingRead = { element, attribute in
                guard CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                      !probe.landed else { return }
                probe.foreignReads += 1
                if probe.foreignReads >= 3 {
                    probe.landed = true
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
                }
            }
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            #expect(probe.foreignReads >= 1, "The foreign focus was positively read")
            #expect(!probe.landed, "Nothing waited for the foreign focus to turn into the strip's")
            #expect(pairs.isEmpty)
            #expect(f.scrollWrites.isEmpty, "The user's scroll is not written back")
            #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.4)
            #expect(f.mixerSelectionWrites.count == 1, "No inverse follows a refused custody")
        }
    }

    final class ReselectProbe: @unchecked Sendable {
        var stage = 0
        var foreignReads = 0
        var landed = false
    }

    @Test("A foreign focus read on a later challenge retires custody so a user's reselection is not cleaned up over")
    func mixerFallbackForeignFocusOnALaterChallengeRetiresCustody() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        configureTracksViewMixerOrder(f) { $0 }
        let foreign = f.builder.element(1_965_902)
        f.builder.setRole(foreign, kAXTextFieldRole as String)
        let probe = ReselectProbe()
        f.mixerSelection = { candidate in
            guard let stripIndex = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == stripIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            if stripIndex == 1 {
                // First challenge lands cleanly while the user scrolls the Tracks area.
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
                f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.4))
            } else {
                // Second challenge: a different control in the same window has focus.
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
                f.routingRead = { element, attribute in
                    if probe.stage == 0 {
                        if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                           let current = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String),
                           CFEqual(current as! AXUIElement, foreign) {
                            probe.foreignReads += 1
                            probe.stage = 1   // this read still returns the foreign focus
                        }
                    } else if probe.stage == 1 {
                        // The user reselects the first challenge's strip before cleanup.
                        probe.stage = 2
                        for (index, header) in f.headers.enumerated() {
                            f.builder.setAttribute(header, kAXSelectedAttribute as String, index == 1)
                        }
                        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                    }
                }
            }
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(probe.foreignReads == 1, "The foreign focus was positively read once")
            #expect(probe.stage == 2 || probe.stage == 1)
            #expect(written == [1, 2], "No inverse is written once custody is retired")
            #expect(f.scrollWrites.isEmpty, "The user's scroll is not written back")
            #expect(pairs.isEmpty)
        }
    }

    @Test("In selection scope a child that lands first under a foreign focus is refused before it can adopt a scroll")
    func narrowMixerFallbackChecksFocusBeforeWaitingForAChildFirstHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        // Strip 1 selects header 0, the original header: the child-first branch.
        configureTracksViewMixerOrder(f) { $0 == 1 ? 0 : $0 }
        let foreign = f.builder.element(1_965_903)
        f.builder.setRole(foreign, kAXTextFieldRole as String)
        let probe = ForeignFocusProbe()
        f.mixerSelection = { candidate in
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == 0)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, foreign)
            f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.4))
            f.routingRead = { element, attribute in
                guard CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                      !probe.landed else { return }
                probe.foreignReads += 1
                if probe.foreignReads >= 2 {   // focus reaches the strip while the header stays put
                    probe.landed = true
                    f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
                }
            }
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let runtime = f.logic()
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let challenged = AXTrackBinding.Binding(window: f.window, header: f.headers[1],
                document: association.document, runtime: runtime, observedStackHeader: false,
                observedHeaders: association.headers)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                narrowChallengeHeaders: [challenged])
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(probe.foreignReads >= 1, "The foreign focus was positively read")
            #expect(!probe.landed, "Nothing waited for the foreign focus to turn into the strip's")
            #expect(written == [1], "No same-header inverse follows a refused custody")
            #expect(f.scrollWrites.isEmpty, "The user's scroll is not written back")
            #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.4)
            #expect(pairs.isEmpty)
        }
    }

    @Test("An explicitly requested held Mixer strip is challenged before unrelated held strips")
    func mixerSelectedChildrenPrioritizesTheRequestedPeer() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let headerIndex: Int
            if CFEqual(candidate, f.strips[3]) { headerIndex = 1 }
            else if CFEqual(candidate, f.strips[1]) { headerIndex = 0 }
            else { return false }
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let requested = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[3], document: association.document)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerStrips: [requested])
            #expect(f.mixerSelectionWrites.count == 2)
            if f.mixerSelectionWrites.count == 2 {
                #expect(CFEqual(f.mixerSelectionWrites[0], f.strips[3]))
                #expect(CFEqual(f.mixerSelectionWrites[1], f.strips[1]))
            }
            #expect(pairs.contains { CFEqual($0.track.header, f.headers[1]) && CFEqual($0.strip.strip, f.strips[3]) })
            #expect(association.effects.restoration == "restored")
        }
    }

    /// 13.0.1, 12-29, 32 tracks: the receiver of a bus stood on track 7. The walk began at track 0, tried the receiver's
    /// strip there, track 7 was selected, and the walk ended without a pair.
    @Test("291: a requested strip is tried with the track of its own name, in any Mixer order")
    func requestedStripIsTriedWithItsOwnTrack() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let owner = [1, 0, 3, 2], names = ["A", "B", "C", "D"]   // the track of every strip
        for (index, header) in f.headers.enumerated() {
            f.builder.setAttribute(header, kAXTitleAttribute as String, names[index])
        }
        for (index, strip) in f.strips.enumerated() {
            let field = try #require(f.builder.makeAXRuntime().children(strip).first)
            f.builder.setAttribute(field, kAXValueAttribute as String, names[owner[index]])
        }
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            guard let strip = f.strips.firstIndex(where: { CFEqual($0, candidate) }) else { return false }
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == owner[strip])
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let requested = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[2], document: association.document)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerStrips: [requested])
            let written = f.mixerSelectionWrites.map { write in f.strips.firstIndex { CFEqual($0, write) } ?? -1 }
            #expect(written == [2, 1], "Only the requested strip and the way back")
            #expect(pairs.contains { CFEqual($0.track.header, f.headers[3]) && CFEqual($0.strip.strip, f.strips[2]) })
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("A false Mixer setter acknowledgement with an exact effect is inverted without publishing a pair")
    func mixerSelectedChildrenFalseAcknowledgementStillRestoresItsExactEffect() async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let forward = f.mixerSelectionWrites.count == 1
            let headerIndex = forward ? 1 : 0
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return !forward
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            #expect(pairs.isEmpty, "A false acknowledgement never publishes the observed target pair")
            #expect(f.mixerSelectionWrites.count == 2)
            let originalHeaderSelected = try #require(
                AXValueExtractors.extractSelectedState(f.headers[0], runtime: f.logic().ax))
            #expect(originalHeaderSelected)
            let restored = try #require(AXHelpers.getAttribute(f.mixer,
                kAXSelectedChildrenAttribute as String, runtime: f.logic().ax) as [AXUIElement]?)
            #expect(restored.count == 1 && CFEqual(restored[0], f.strips[1]))
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("A Mixer challenge landing on a different exact held header is cleanup custody only")
    func mixerSelectedChildrenWrongTargetEffectIsExactlyInverted() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let headerIndex = f.mixerSelectionWrites.count == 1 ? 2 : 0
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let requested = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[3], document: association.document)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerStrips: [requested])
            #expect(pairs.isEmpty, "The different exact header is never adopted as the requested association")
            #expect(f.mixerSelectionWrites.count == 2)
            let originalHeaderSelected = try #require(
                AXValueExtractors.extractSelectedState(f.headers[0], runtime: f.logic().ax))
            #expect(originalHeaderSelected)
            let restored = try #require(AXHelpers.getAttribute(f.mixer,
                kAXSelectedChildrenAttribute as String, runtime: f.logic().ax) as [AXUIElement]?)
            #expect(restored.count == 1 && CFEqual(restored[0], f.strips[1]))
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("Mixer selected-child fallback refuses unowned, ambiguous, ineffective, or unrestorable transitions",
          arguments: ["missing_peer", "duplicate_peer", "foreign_peer", "setter_false", "success_no_effect",
                      "duplicate_child", "nonreciprocal", "inverse_failure", "census_drift"])
    func mixerSelectedChildrenFallbackRetainsFailClosedBoundaries(mode: String) async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let write = f.mixerSelectionWrites.count
            if mode == "setter_false" || (mode == "inverse_failure" && write == 2) { return false }
            if mode == "success_no_effect" { return true }
            let target = write == 1 ? 1 : 0
            if mode != "nonreciprocal" {
                for (index, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, index == target)
                }
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                mode == "duplicate_child" ? [candidate, candidate] : [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            if mode == "census_drift", write == 1 { f.builder.setChildren(f.mixer, [candidate]) }
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let peer: AXMixerStripBinding.Binding
            if mode == "missing_peer" {
                peer = .init(window: f.window, mixer: f.mixer, strip: f.builder.element(1_965_799),
                    document: association.document)
            } else if mode == "foreign_peer" {
                peer = .init(window: f.window, mixer: f.builder.element(1_965_798), strip: f.strips[0],
                    document: association.document)
            } else {
                peer = .init(window: f.window, mixer: f.mixer, strip: f.strips[0],
                    document: association.document)
            }
            let peers = mode == "duplicate_peer" ? [peer, peer] : [peer]
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerStrips: peers)
            #expect(pairs.isEmpty)
            if ["missing_peer", "duplicate_peer", "foreign_peer"].contains(mode) {
                #expect(f.selections.isEmpty && f.mixerSelectionWrites.isEmpty)
            }
            if mode == "inverse_failure" || mode == "census_drift" {
                #expect(association.effects.restoration != "restored")
            }
            if mode == "nonreciprocal" {
                // The header never followed the child, so nothing is paired. The
                // Mixer's selected child did move; the exact original child is
                // written back and header, child and focus are read to match.
                let child = try #require(AXHelpers.getAttribute(f.mixer,
                    kAXSelectedChildrenAttribute as String, runtime: f.logic().ax) as [AXUIElement]?)
                #expect(child.count == 1 && CFEqual(child[0], f.strips[1]))
                #expect(selectedHeaders(f) == [true, false])
                #expect(association.effects.restoration == "restored")
            }
        }
    }

    @Test("A verified rail selection path never writes Mixer selected children")
    func existingRailSelectionPathDoesNotUseTheLogic13Fallback() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.mixerSelection = { _ in
            Issue.record("The Logic 12 rail path must not write Mixer selected children")
            return false
        }
        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2 && f.selections == [1, 0])
        #expect(f.mixerSelectionWrites.isEmpty)
    }

    @Test("Selection capability and late reference callbacks cannot cross the final held action proof",
          arguments: ["rail_document", "rail_focus", "mixer_track_viewport", "mixer_geometry",
                      "mixer_late_reference_focus"])
    func selectionCapabilityEffectsAreBookendedBeforeEitherSetter(mode: String) async throws {
        let f = try Fixture(withViewport: true)
        let mixerMode = mode.hasPrefix("mixer_")
        if mixerMode {
            f.fault = "no_op"
            f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
            f.mixerSelection = { candidate in
                let headerIndex = CFEqual(candidate, f.strips[0]) ? 1 : 0
                for (index, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
                }
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
                return true
            }
        }
        if mode == "mixer_geometry" {
            f.configureDelayedReceiverMixerGeometry()
            let owner = try #require(f.routingDelayedMixerOwner)
            f.builder.setRole(owner, kAXGroupRole as String)
            f.builder.setAttribute(owner, kAXDescriptionAttribute as String, "Mixer")
            f.builder.setChildren(owner, [f.mixer])
            f.builder.setChildren(f.window, [f.rail, owner, f.builder.element(1_965_720), f.scroll])
        }
        f.routingSettableRead = { _, _ in }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            f.routingSettableRead = { element, attribute in
                guard attribute == kAXSelectedChildrenAttribute as String,
                      !f.selectionCapabilityMutated else { return }
                if !mixerMode, CFEqual(element, f.rail) {
                    f.selectionCapabilityMutated = true
                    if mode == "rail_document" {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String,
                            "file:///tmp/Foreign.logicx")
                    } else {
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                            f.builder.element(1_965_799))
                    }
                }
                if mixerMode, CFEqual(element, f.mixer) {
                    f.selectionCapabilityMutated = true
                    if mode == "mixer_track_viewport" {
                        f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.4))
                    } else if mode == "mixer_geometry" {
                        f.builder.setAttribute(f.routingDelayedMixerHorizontal!, kAXValueAttribute as String,
                            NSNumber(value: 0.75))
                    }
                }
            }
            let pairs = await association.observe(referenceIsCurrent: {
                if mode == "mixer_late_reference_focus", f.selectionCapabilityMutated {
                    f.postCapabilityReferenceReads += 1
                    if f.postCapabilityReferenceReads == 2 {
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                            f.builder.element(1_965_797))
                    }
                }
                return true
            }, stoppingWhen: { false }, allHeldHeaders: true)
            #expect(pairs.isEmpty)
            #expect(f.mixerSelectionWrites.isEmpty)
            #expect(f.selections == (mixerMode ? [1] : []))
        }
        if mode == "mixer_track_viewport" {
            #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.4)
        }
        if mode == "mixer_geometry" {
            #expect((f.builder.attributeValue(f.routingDelayedMixerHorizontal!,
                kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.75)
        }
    }

    @Test("The already selected requested Mixer peer is skipped for a distinct exact challenge and inverse")
    func requestedOriginalMixerPeerDoesNotConsumeTheForwardChallenge() async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "no_op"
        f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.mixerSelection = { candidate in
            let headerIndex = CFEqual(candidate, f.strips[0]) ? 1 : 0
            for (index, header) in f.headers.enumerated() {
                f.builder.setAttribute(header, kAXSelectedAttribute as String, index == headerIndex)
            }
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
            return true
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.get_input_bus_verified"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let original = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[1], document: association.document)
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerStrips: [original])
            #expect(f.mixerSelectionWrites.count == 2)
            if f.mixerSelectionWrites.count == 2 {
                #expect(CFEqual(f.mixerSelectionWrites[0], f.strips[0]))
                #expect(CFEqual(f.mixerSelectionWrites[1], f.strips[1]))
            }
            #expect(pairs.contains { CFEqual($0.track.header, f.headers[0])
                && CFEqual($0.strip.strip, f.strips[1]) })
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("A retained passive window focus uses the reciprocal selected child")
    func passiveWindowFocusUsesTheReciprocalSelectedChildWithoutWaitingForFocusMovement() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.selectionKeepsPassiveWindowFocus = true
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.window)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false,
                allowsSelectedChildRailEntry: true))
            let referenceDeadline = ContinuousClock.now.advanced(by: .milliseconds(700))
            let pairs = await association.observe(referenceIsCurrent: {
                ContinuousClock.now < referenceDeadline
            }, stoppingWhen: { false }, allHeldHeaders: true)
            #expect(f.selections == [1, 2, 3, 0])
            #expect(pairs.count == 4)
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("First Send aims the Mixer fallback at the redrawn source and still requires its exact header",
          arguments: [false, true], [false, true])
    func freshSendChallengesRedrawnSource(wrongHeader: Bool, captureViewport: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        if captureViewport {
            for (index, strip) in f.strips.enumerated() {
                f.builder.setFrame(strip, x: CGFloat(index) * 100, y: 50, width: 100, height: 300)
            }
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_send_output_verified"))
        defer { gate.release(claim) }
        try await OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[3]) })
            #expect(CFEqual(source.strip.strip, f.strips[2]))
            let mixerBefore: AccessibilityChannel.HeldSelectionAssociation.MixerViewportGeometry?
            if captureViewport {
                mixerBefore = try #require(AccessibilityChannel.mixerBeforeWrite(
                    on: source.strip, pair: source, runtime: f.logic())?.geometry)
            } else {
                mixerBefore = nil
            }
            let replacement = f.builder.element(1_965_899)
            if let frame = mixerBefore?.frames[2] {
                f.builder.setFrame(replacement, x: frame.minX, y: frame.minY, width: frame.width, height: frame.height)
            }
            f.builder.setRole(replacement, kAXLayoutItemRole as String)
            f.builder.setChildren(replacement, [])
            // This new strip takes focus. Missing mock attributes yield success(nil),
            // whereas passive strip custody requires definitive editor absence.
            f.routingReadResult = { element, attribute in
                guard CFEqual(element, replacement), [kAXValueAttribute, kAXSelectedTextAttribute,
                    kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                    .map({ $0 as String }).contains(attribute) else { return nil }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            let current = [f.strips[0], f.strips[1], replacement, f.strips[3]]
            f.builder.setChildren(f.mixer, current)
            f.fault = "no_op"
            f.builder.setAttributeSettable(f.mixer, kAXSelectedChildrenAttribute as String, true)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [current[1]])
            f.mixerSelection = { candidate in
                let i = f.strips.firstIndex { CFEqual($0, candidate) } ?? 2 // replacement
                let landed = [1, 0, wrongHeader ? 2 : 3, 2][i]
                for (row, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, row == landed)
                }
                f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [candidate])
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, candidate)
                return true
            }
            // No occupied control: only a proved renewal can reach that next refusal.
            let result = await AXMixerStripBinding.$outputAssociation.withValue(source) {
                await AccessibilityChannel.finishFreshSendCreation(original: source.strip,
                    mixerBefore: mixerBefore, population: f.strips, peerSlots: Array(repeating: [], count: 4),
                    extras: [:], runtime: f.logic(), timing: nil)
            }
            let writes = f.mixerSelectionWrites.map { item in current.firstIndex { CFEqual($0, item) } ?? -1 }
            // Its own strip and back: a writer needs no other track (13.0.1).
            #expect(writes == [2, 1])
            guard case .success(let json) = result.result else { Issue.record("Expected State B"); return }
            let body = try #require(sharedJSONObject(json))
            #expect(body["state"] as? String == "B")
            let effects = try #require(body["ui_effects"] as? [String: Any])
            #expect((effects["restoration"] as? String) == (captureViewport ? "restored" : "not_verified"))
            let missingBaseline: String? = captureViewport ? nil : "association_mixer_viewport_baseline_unavailable"
            #expect((effects["reason"] as? String) == (wrongHeader ? "association_selection_unverified" : missingBaseline))
            if !wrongHeader {
                let hint = try #require(body["hint"] as? String)
                #expect(hint.hasPrefix("Fresh occupied control"))
            }
        }
    }

    @Test
    func inputWriterRenewsUnselectedSourceWithoutWalkingUnrelatedPeers() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[3]) })
            let selectionCount = f.selections.count
            let renewal = await AccessibilityChannel.renewInputWriterSource(source, original: source.strip,
                runtime: f.logic(), sourceDisposition: .readObservation)
            let actual = try #require(renewal.source)
            #expect(actual.originalTrack.matches(source.track) && actual.pair.track.matches(source.track))
            #expect(Array(f.selections.dropFirst(selectionCount)).first == 3,
                "The input consumer must request the exact retained header priority, not merely expose an unused helper")
            #expect(!f.selections.dropFirst(selectionCount).contains(2))
            #expect(renewal.effects.restoration == "restored")
        }
    }

    @Test("Original-header renewal actually challenges its retained native source before optional peers")
    func sourceRenewalPrioritizesItsActualNativeHeader() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[3]) })
            let selectionCount = f.selections.count
            let renewal = await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                runtime: f.logic(), selectedHeaderRequired: false, sourceDisposition: .readObservation)
            let actual = try #require(renewal.source)
            #expect(actual.originalTrack.matches(source.track) && actual.pair.track.matches(source.track))
            #expect(Array(f.selections.dropFirst(selectionCount)).first == 3,
                "The input consumer must request the exact retained header priority, not merely expose an unused helper")
            #expect(actual.observation.headers.count == 4 && actual.observation.strips.count == 4)
            #expect(renewal.effects.restoration == "restored")
        }
    }

    @Test("Optional peer discovery ends only after the requested native strips were actually associated",
          arguments: ["owned", "late_peer", "missing_peer", "foreign_document", "unrequested_census_change"])
    func requestedNativePeersEndOnlyOptionalDiscovery(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let originalPairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let first = try #require(originalPairs.first { CFEqual($0.track.header, f.headers[1]) })
            let second = try #require(originalPairs.first { CFEqual($0.track.header, f.headers[fault == "late_peer" ? 3 : 2]) })
            let absent = AXTrackBinding.Binding(window: f.window,
                header: f.builder.element(965_992_001), document: initial.document, runtime: f.logic())
            let foreign = AXTrackBinding.Binding(window: f.window,
                header: second.track.header, document: "file:///Foreign.logicx", runtime: f.logic())
            let targets = [first.track, fault == "missing_peer" ? absent : fault == "foreign_document" ? foreign : second.track]
            let count = f.selections.count
            if fault == "late_peer" {
                f.routingSelection = { index in
                    guard index == 2 else { return }
                    f.routingLateScopeInjected = true
                    let replacement = f.builder.element(965_992_210)
                    f.builder.setRole(replacement, kAXLayoutItemRole as String)
                    f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
                    f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
                    f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[3]))
                    f.builder.setChildren(f.mixer, [f.strips[0], f.strips[1], f.strips[2], replacement])
                }
            }
            if fault == "unrequested_census_change" {
                f.routingSelection = { index in
                    if index == 2 {
                        f.routingLateScopeInjected = true
                        f.builder.setChildren(f.rail, [f.headers[0], f.headers[1], f.headers[2]])
                    }
                }
            }
            let observation = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await observation.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerHeaders: targets)
            let selected = Array(f.selections.dropFirst(count))
            if fault == "owned" || fault == "late_peer" {
                #expect(selected == (fault == "late_peer" ? [1, 3, 0] : [1, 2, 0]),
                    "Observe requested native peers before unrelated headers")
                #expect(!f.routingLateScopeInjected)
                #expect(pairs.count == 3 && !pairs.contains { CFEqual($0.track.header, f.headers[fault == "late_peer" ? 2 : 3]) })
                #expect(observation.headers.count == 4 && observation.strips.count == 4)
                #expect(observation.effects.restoration == "restored")
            } else if fault == "unrequested_census_change" {
                #expect(f.routingLateScopeInjected && pairs.isEmpty)
            } else {
                #expect(selected == [1, 2, 3, 0], "Unobserved or foreign native peers must not terminate collection early")
                #expect(pairs.count == 4)
                #expect(!pairs.contains { $0.track.matches(fault == "missing_peer" ? absent : foreign) })
            }
        }
    }

    @Test("Captured physical receivers end discovery only after actual original-header relationships",
          arguments: ["owned", "foreign_document", "foreign_window", "foreign_mixer",
                      "same_label_foreign_strip", "required_retired", "unrelated_retired"])
    func capturedNativeReceiversAvoidUnrelatedSelectionRetirement(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, observingPeerHeaders: [])
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[0]) })
            let peer = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer,
                strip: f.strips[0], document: initial.document)
            let foreign = f.builder.element(965_992_100)
            f.builder.setRole(foreign, kAXLayoutItemRole as String)
            let capturedName = try #require(f.builder.attributeValue(f.builder.element(1_965_713),
                kAXValueAttribute as String) as? String)
            let foreignName = f.builder.element(965_992_102)
            f.builder.setRole(foreignName, kAXTextFieldRole as String)
            f.builder.setAttribute(foreignName, kAXDescriptionAttribute as String, "Name")
            f.builder.setAttribute(foreignName, kAXValueAttribute as String, capturedName)
            f.builder.setChildren(foreign, [foreignName])
            let foreignWindow = f.builder.element(965_992_103), foreignMixer = f.builder.element(965_992_104)
            f.builder.setRole(foreignWindow, kAXWindowRole as String)
            f.builder.setRole(foreignMixer, kAXGroupRole as String)
            f.builder.setChildren(foreignWindow, [foreignMixer]); f.builder.setChildren(foreignMixer, [])
            let second = AXMixerStripBinding.Binding(window: fault == "foreign_window" ? foreignWindow : f.window,
                mixer: fault == "foreign_mixer" ? foreignMixer : f.mixer,
                strip: fault == "same_label_foreign_strip" ? foreign : f.strips[3],
                document: fault == "foreign_document" ? "file:///Foreign.logicx" : initial.document)
            let count = f.selections.count
            f.routingSetter = { element, attribute, value in
                let challenge = fault == "required_retired" || fault == "unrelated_retired" ? 2 : 3
                guard !f.routingLateScopeInjected, CFEqual(element, f.rail),
                      attribute == kAXSelectedChildrenAttribute as String,
                      let chosen = value as? [AXUIElement], chosen.count == 1,
                      CFEqual(chosen[0], f.headers[challenge]) else { return nil }
                f.routingLateScopeInjected = true
                f.selections.append(challenge)
                let changed = fault == "required_retired" ? 3 : 2
                let replacement = f.builder.element(965_992_101)
                for name in [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                             kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute] as [String] {
                    if let current = f.builder.attributeValue(f.strips[changed], name) {
                        f.builder.setAttribute(replacement, name, current)
                    }
                }
                f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[changed]))
                f.builder.setChildren(f.mixer, f.strips.enumerated().map { $0.offset == changed ? replacement : $0.element })
                for (index, header) in f.headers.enumerated() {
                    f.builder.setAttribute(header, kAXSelectedAttribute as String, index == challenge)
                }
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String,
                    fault == "unrelated_retired" ? f.strips[3] : replacement)
                return true
            }
            let renewed = await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                runtime: f.logic(), sourceDisposition: .readObservation, observingPeerStrips: [peer, second])
            if fault == "owned" {
                let actual = try #require(renewed.source)
                #expect(Array(f.selections.dropFirst(count)) == [1, 2, 0])
                #expect(!f.routingLateScopeInjected, "Do not select the unrelated header whose native strip retires")
                #expect(actual.pair.track.matches(source.track) && actual.pair.strip.matches(source.strip))
                #expect(actual.observedPairs.count == 3 && actual.observation.strips.count == 4)
                #expect(renewed.effects.restoration == "restored")
            } else if ["foreign_document", "foreign_window", "foreign_mixer",
                       "same_label_foreign_strip"].contains(fault) {
                #expect(!f.routingLateScopeInjected,
                    "An invalid binding must be rejected before reaching the retirement injector")
                #expect(Array(f.selections.dropFirst(count)).isEmpty,
                    "An invalid binding must not cause a new selection")
                #expect(renewed.source == nil)
                #expect(renewed.effects.reason == "association_selection_unverified")
            } else {
                #expect(f.routingLateScopeInjected, "Reach the actual native retirement instead of trusting invalid candidates")
                #expect(renewed.source == nil)
            }
        }
    }

    @Test("Input source renewal forwards actual peer custody without optional unrelated selections")
    func inputRenewalForwardsActualNativePeerCollection() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[3]) })
            let peer = try #require(pairs.first { CFEqual($0.track.header, f.headers[1]) })
            let count = f.selections.count
            let renewed = await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                runtime: f.logic(), selectedHeaderRequired: false, sourceDisposition: .readObservation,
                observingPeerHeaders: [peer.track])
            let actual = try #require(renewed.source)
            #expect(Array(f.selections.dropFirst(count)) == [3, 1, 0])
            #expect(actual.pair.track.matches(source.track) && actual.observedPairs.count == 3)
            #expect(actual.observation.headers.count == 4 && actual.observation.strips.count == 4)
            #expect(renewed.effects.restoration == "restored")
        }
    }

    @Test("A retained header read renews its exact original rail and lifetime without whole-window rediscovery",
          arguments: ["owned", "foreign_scope", "missing_peer", "rail_role", "header_shape"])
    func originalHeldRailRetainsHeaderIdentity(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.useBulkReads = true
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let binding = AXTrackBinding.Binding(window: f.window, header: f.headers[0],
                document: held.document, runtime: runtime, observedStackHeader: false, observedHeaders: held.headers)
            #expect(binding.currentIndex() == 0)
            var scope = held
            if fault == "foreign_scope" {
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                scope = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                    logic: runtime, expectedProject: nil, requiresProjectReference: false))
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, held.document)
            }
            if fault == "missing_peer" { f.builder.setChildren(f.rail, Array(f.headers.dropLast())) }
            if fault == "rail_role" { f.builder.setRole(f.rail, kAXButtonRole as String) }
            if fault == "header_shape" {
                let arrow = f.builder.element(965_992_002)
                f.builder.setRole(arrow, kAXDisclosureTriangleRole as String)
                f.builder.setAttribute(arrow, kAXValueAttribute as String, NSNumber(value: 1))
                f.builder.setChildren(f.headers[0], f.builder.makeAXRuntime().children(f.headers[0]) + [arrow])
            }
            f.heldHeaderDiscoveryScans = 0
            f.routingRead = { element, attribute in
                if CFEqual(element, f.window), attribute == kAXRoleAttribute as String,
                   f.activeBulkAttributes == [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String] {
                    f.heldHeaderDiscoveryScans += 1
                }
            }
            let actual = binding.currentIndex(in: scope)
            if fault == "owned" {
                #expect(actual == 0)
                #expect(f.heldHeaderDiscoveryScans == 0, "Renew the original rail, not another global discovery")
            } else { #expect(actual == nil) }
            if fault == "foreign_scope" {
                #expect(binding.currentIndex() == 0, "A foreign proof cannot retire an otherwise current original binding")
            }
            if fault == "missing_peer" {
                f.builder.setChildren(f.rail, f.headers)
                #expect(binding.currentIndex() == nil, "Restoration cannot erase an observed lifetime loss")
            }
            if fault == "rail_role" {
                f.builder.setRole(f.rail, kAXGroupRole as String)
                #expect(binding.currentIndex(in: scope) == nil, "A lost native scope cannot revive when its role returns")
            }
            #expect(f.selections.isEmpty && f.focusRestorationWrites.isEmpty)
        }
    }

    @Test("A post-input source receipt renews its original native rail and Mixer without rediscovering the window",
          arguments: ["owned", "foreign_scope", "missing_strip", "mixer_role"])
    func renewedInputSourceUsesItsActualHeldRail(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.useBulkReads = true
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let pair = try #require(pairs.first { CFEqual($0.track.header, f.headers[0]) })
            let observed = await AccessibilityChannel.renewSourceThroughOriginalHeader(pair, original: pair.strip,
                runtime: runtime, sourceDisposition: .readObservation)
            let originalSource = try #require(observed.source)
            var source = originalSource
            let originalMixerRole = try #require(AXHelpers.getRole(f.mixer, runtime: runtime.ax))
            if fault == "foreign_scope" {
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                let foreign = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                    logic: runtime, expectedProject: nil, requiresProjectReference: false))
                f.builder.setAttribute(f.window, kAXDocumentAttribute as String, held.document)
                source = .init(pair: source.pair, index: source.index, original: source.original,
                    originalTrack: source.originalTrack, observation: foreign, observedPairs: source.observedPairs)
            }
            if fault == "missing_strip" { f.builder.setChildren(f.mixer, Array(f.strips.dropLast())) }
            if fault == "mixer_role" { f.builder.setRole(f.mixer, kAXButtonRole as String) }
            f.heldHeaderDiscoveryScans = 0
            f.coupledGuardPopulationScans = 0
            f.routingRead = { element, attribute in
                if CFEqual(element, f.window), attribute == kAXRoleAttribute as String,
                   f.activeBulkAttributes == [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String] {
                    f.heldHeaderDiscoveryScans += 1
                }
            }
            let permitted = source.permits(runtime: runtime)
            if fault == "owned" {
                #expect(permitted)
                #expect(f.heldHeaderDiscoveryScans == 0, "The actual source consumer must use its retained native scope")
                #expect(f.coupledGuardPopulationScans == 0, "An admitted original Mixer must use fresh bound census, not another whole-window discovery")
            } else { #expect(!permitted) }
            if fault == "foreign_scope" {
                #expect(originalSource.permits(runtime: runtime), "A foreign proof cannot retire the valid original source")
            }
            if fault == "missing_strip" {
                f.builder.setChildren(f.mixer, f.strips)
                #expect(!source.permits(runtime: runtime), "An observed missing Mixer peer ends this scope even if it returns")
            }
            if fault == "mixer_role" {
                f.builder.setRole(f.mixer, originalMixerRole)
                #expect(!source.permits(runtime: runtime), "A positively observed foreign Mixer role cannot revive this read scope")
            }
        }
    }

    @Test("Send readback repeats an unread control bar only under ownership")
    func sendReadbackTransport() throws {
        let f = try Fixture(withViewport: true)
        defer { f.removeBundle() }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "mixer.set_send_mode_verified"))
        func stopped(_ play: Bool?, _ record: Bool?) -> Bool? {
            AccessibilityChannel.routingTransportStopped(playing: play, recording: record,
                retryIn: f.window, runtime: f.logic())
        }
        try OperationTraceContext.$current.withValue(.init(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) })) {
            let recovered = try #require(stopped(nil, false))
            #expect(recovered)
            let active = try #require(stopped(true, nil))
            #expect(!active)
            let record = f.builder.element(1_965_722)
            f.builder.setAttribute(record, kAXValueAttribute as String, 1)
            let recording = try #require(stopped(false, nil))
            #expect(!recording)
            f.builder.setAttribute(record, kAXValueAttribute as String, 2)
            #expect(stopped(false, nil) == nil)
            f.builder.setAttribute(record, kAXValueAttribute as String, 0)
            gate.release(claim)
            #expect(stopped(nil, nil) == nil)
        }
    }

    @Test("A retired source renewal keeps its guard live by reusing the held Mixer at rail focus",
          arguments: ["normal", "retired_child", "missing_child", "gate_loss", "strip_count"])
    func retiredSourceRenewalReusesHeldMixerBeforeGuardedHelp(_ fault: String) async throws {
        let f = try Fixture(withViewport: true)
        defer { f.removeBundle() }
        let gate = LogicMutationGate()
        let lost = SagaAbandonFlag()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { !lost.value && gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true)
            let source = try #require(pairs.first { CFEqual($0.track.header, f.headers[0]) })

            if fault == "strip_count" { f.setInputGeometry(top: 50, renewed: false) }
            let geometry = fault == "strip_count" ? held.observedMixerViewportGeometry() : nil
            let injected = SagaAbandonFlag()
            let replacement = f.builder.element(1_965_998)
            f.builder.setRole(replacement, kAXLayoutItemRole as String)
            f.builder.setAttribute(replacement, kAXNumberOfCharactersAttribute as String, 0)
            f.builder.setAttribute(replacement, kAXInsertionPointLineNumberAttribute as String, 0)
            f.builder.setChildren(replacement, f.builder.makeAXRuntime().children(f.strips[1]))
            f.routingReplacement = replacement
            f.builder.setChildren(f.mixer, [f.strips[0], replacement])
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [replacement])
            f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, false)
            f.selectionKeepsPassiveRailFocus = true
            f.routingReadResult = { element, attribute in
                if !injected.value, ["retired_child", "missing_child", "gate_loss"].contains(fault),
                   CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    injected.set(true)
                    if fault == "gate_loss" { lost.set(true) }
                    if fault == "retired_child" { Thread.sleep(forTimeInterval: 2.05) }
                    return .success((fault == "retired_child" ? [f.strips[1]] : []) as NSArray)
                }
                if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                    kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                    .map({ $0 as String }).contains(attribute) {
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return nil
            }

            let focus = AccessibilityChannel.OwnedTrackStackObservationNavigation.ReadFocusScope()
            focus.retainAssociation(held)
            let guardian = AXHelpers.HelpReadGuard(allowHelpReads: true, stop: { !focus.permits() })
            var checkpoint: String?
            let observed = await AXHelpers.HelpReadGuard.$current.withValue(guardian) {
                await AccessibilityChannel.renewSourceThroughOriginalHeader(source, original: source.strip,
                    runtime: runtime, sourceDisposition: .retiredOriginal,
                    restoringMixerGeometry: geometry,
                    addedStrips: fault == "strip_count" ? 1 : 0,
                    observingReadFocus: { focus.retainAssociation($0) },
                    sendEntryRefused: { checkpoint = $0 })
            }
            if fault == "strip_count" || fault == "gate_loss" {
                #expect(observed.source == nil)
                #expect(checkpoint == (fault == "strip_count" ? "strip_count" : "entry_selected_child"))
                #expect(!observed.effects.navigationPerformed)
                return
            }
            if fault != "normal" { #expect(injected.value) }
            #expect(checkpoint == nil)
            let renewed = try #require(observed.source)
            #expect(!guardian.stopped,
                "The retired strip census must not latch Help before the current held Mixer is observed")
            #expect(renewed.pair.track.matches(source.track))
            #expect(CFEqual(renewed.pair.strip.strip, replacement))
            #expect(renewed.permits(runtime: runtime))
            #expect(observed.effects.restoration == "restored")
        }
    }

    @Test("Association publication uses fresh original census rows and refuses late native scope loss",
          arguments: ["owned", "late_peer", "late_rail_role"])
    func associationPublicationKeepsItsActualNativeCensus(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.useBulkReads = true
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let held = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            f.routingRead = { element, attribute in
                if CFEqual(element, f.window), attribute == kAXRoleAttribute as String,
                   f.activeBulkAttributes == [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String] {
                    f.heldHeaderDiscoveryScans += 1
                }
            }
            f.routingChildrenRead = { element in
                if fault != "owned", !f.routingLateScopeInjected, f.selections.count >= 4,
                   f.selections.last == held.originalIndex, CFEqual(element, f.headers[2]) {
                    f.routingLateScopeInjected = true
                    if fault == "late_peer" { f.builder.setChildren(f.rail, Array(f.headers.dropLast())) }
                    else { f.builder.setRole(f.rail, kAXButtonRole as String) }
                }
            }
            let pairs = await held.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            if fault == "owned" {
                #expect(pairs.count == 4 && held.effects.restoration == "restored")
                #expect(held.headers.count == 4 && held.strips.count == 4)
                #expect(f.heldHeaderDiscoveryScans == 0, "Use the producer's actual final strict census, not a new global population for each binding")
            } else {
                #expect(f.routingLateScopeInjected, "Inject the native change after the actual selection inverse")
                #expect(pairs.isEmpty, "Late native scope loss must withhold the whole association result")
            }
        }
    }

    @Test("Original-header collection renews its reference through the same qualified rail")
    func originalHeaderCollectionUsesItsActualReferenceScope() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.useBulkReads = true
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        try await OperationTraceContext.$current.withValue(context) {
            let runtime = f.logic()
            let initial = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: runtime, expectedProject: nil, requiresProjectReference: false))
            let pairs = await initial.observe(referenceIsCurrent: { true }, stoppingWhen: { false }, allHeldHeaders: true)
            let pair = try #require(pairs.first { CFEqual($0.track.header, f.headers[initial.originalIndex]) })
            f.routingRead = { element, attribute in
                if f.heldHeaderDiscoveryActive, CFEqual(element, f.window), attribute == kAXRoleAttribute as String,
                   f.activeBulkAttributes == [kAXRoleAttribute, kAXIdentifierAttribute, kAXChildrenAttribute] as [String] {
                    f.heldHeaderDiscoveryScans += 1
                }
            }
            let observed = await AccessibilityChannel.renewSourceThroughOriginalHeader(pair, original: pair.strip,
                runtime: runtime, sourceDisposition: .readObservation,
                observingReadFocus: { _ in f.heldHeaderDiscoveryActive = true })
            let source = try #require(observed.source)
            #expect(f.heldHeaderDiscoveryActive && observed.effects.restoration == "restored")
            #expect(source.originalTrack.matches(pair.track) && source.observation.headers.count == 4)
            #expect(f.heldHeaderDiscoveryScans == 0, "After admission, reference checks and binding publication must renew the original native rail")
        }
    }

    @Test("Measured population cost reserves both rechecks without an unrelated quarter-deadline cap",
          arguments: [6, 11, 16])
    func measuredCollectionUsesAvailableTimeWithoutSpendingRecheckReserve(elapsedSeconds: Int) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let start = ContinuousClock.now
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                                            deadline: start.advanced(by: .seconds(20)))
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, populationReadDuration: .seconds(2), collectionNow: {
                    start.advanced(by: f.selections.isEmpty ? .zero : .seconds(elapsedSeconds))
                })
            if elapsedSeconds < 16 {
                #expect(f.selections == [1, 2, 3, 0])
                #expect(pairs.count == 4)
            } else {
                #expect(f.selections == [1, 0], "The measured two-read reserve still ends optional challenges")
                #expect(pairs.count == 2)
            }
            #expect(association.effects.restoration == "restored")
        }
    }

    @Test("Insufficient measured recheck time refuses optional navigation without inventing instability")
    func measuredRecheckReservePreservesUnchangedInitialPopulation() async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let start = ContinuousClock.now
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) },
                                            deadline: start.advanced(by: .seconds(20)))
        try await OperationTraceContext.$current.withValue(context) {
            let association = try #require(AccessibilityChannel.HeldSelectionAssociation(window: f.window,
                logic: f.logic(), expectedProject: nil, requiresProjectReference: false))
            let pairs = await association.observe(referenceIsCurrent: { true }, stoppingWhen: { false },
                allHeldHeaders: true, populationReadDuration: .seconds(11), collectionNow: { start })
            #expect(pairs.isEmpty)
            #expect(f.selections.isEmpty)
            #expect(f.focusRestorationWrites.isEmpty)
            #expect(f.scrollWrites.isEmpty)
            #expect(!association.effects.navigationPerformed)
            #expect(association.effects.attempted.isEmpty)
            #expect(association.effects.restoration == "not_applicable")
            #expect(association.effects.reason == nil)
        }
    }

    @Test("Final focus-restoration reads cannot overwrite foreign focus or a retired reference",
          arguments: ["reference", "foreign_focus"])
    func finalFocusInverseCustodyReadCannotAuthorizeItsWrite(fault: String) async throws {
        func observe(_ f: Fixture) async throws -> SessionPopulationObservation.FreshPopulation {
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            return try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                    fileReader: .unavailable,
                    navigationReferenceIsCurrent: { f.referenceCurrent }, stoppingWhen: { false })
            }
        }
        let calibration = try Fixture(withViewport: true, fourTracks: true)
        calibration.fault = "restore_retains_held_focus"
        calibration.builder.setAttributeSettable(calibration.strips[1], kAXFocusedAttribute as String, true)
        calibration.routingRead = { element, attribute in
            if calibration.selections == [1, 2, 3, 0], CFEqual(element, calibration.builder.element(1_965_721)),
               attribute == kAXValueAttribute as String { calibration.cleanupTransportReads += 1 }
        }
        let positive = try await observe(calibration)
        #expect(positive.selectionAssociations.count == 3)
        #expect(calibration.focusRestorationWrites.count == 1)
        #expect(calibration.cleanupTransportReadsAtWrite > 0)
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "restore_retains_held_focus"
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingRead = { element, attribute in
            if f.selections == [1, 2, 3, 0], CFEqual(element, f.builder.element(1_965_721)),
               attribute == kAXValueAttribute as String {
                f.cleanupTransportReads += 1
                if f.cleanupTransportReads == calibration.cleanupTransportReadsAtWrite {
                    f.cleanupScopeInjected = true
                    if fault == "reference" { f.referenceCurrent = false }
                    else {
                        let editor = f.builder.element(1_965_989)
                        f.builder.setRole(editor, kAXTextFieldRole as String)
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                    }
                }
            }
        }
        let refused = try await observe(f)
        #expect(f.cleanupScopeInjected, "Inject at the actual final custody read before the explicit inverse")
        #expect(f.focusRestorationWrites.isEmpty)
        #expect(refused.selectionAssociations.isEmpty)
        #expect(refused.uiEffects.restoration == "not_restored")
    }

    @Test("Focus cleanup refuses lost custody and never treats a setter acknowledgement as restoration",
          arguments: ["unsettable", "document", "foreign_focus", "retired_original", "playing", "newer_viewport", "ack_only"])
    func focusCleanupRequiresOriginalCustodyAndObservedEffect(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.fault = "restore_retains_held_focus"
        f.focusRestorationAckOnly = fault == "ack_only"
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, fault != "unsettable")
        if fault != "unsettable", fault != "ack_only" {
            f.routingRead = { element, attribute in
                guard !f.cleanupScopeInjected, f.selections == [1, 2, 3, 0],
                      CFEqual(element, f.strips[1]), attribute == kAXNumberOfCharactersAttribute as String else { return }
                f.cleanupScopeInjected = true
                switch fault {
                case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                case "foreign_focus": f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.headers[0])
                case "retired_original": f.builder.setChildren(f.mixer, f.strips.filter { !CFEqual($0, f.strips[1]) })
                case "playing": f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
                case "newer_viewport": f.builder.setAttribute(f.scroll, kAXValueAttribute as String, NSNumber(value: 0.6))
                default: Issue.record("Unknown cleanup counterexample")
                }
            }
        }
        let body = try await inspect(f)
        #expect(f.selections == [1, 2, 3, 0])
        if fault != "unsettable", fault != "ack_only" { #expect(f.cleanupScopeInjected) }
        #expect(f.focusRestorationWrites.count == (fault == "ack_only" ? 1 : 0))
        #expect(f.scrollWrites.isEmpty)
        #expect(body["associations"] == nil)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test("Selection scope retains its bounded challenge and excludes unselected pairs")
    func selectionInspectionDoesNotScanAllHeldHeaders() async throws {
        let f = try Fixture(fourTracks: true)
        let body = try await inspect(f, scope: "selection")
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 1 && rows.first?["track_index"] as? Int == 0)
        #expect(f.selections == [1, 0])
    }

    @Test("Selection scope restores its original passive focus without using the inverse as pair evidence",
          arguments: ["aligned", "moving", "unsettable", "ack_only", "unreported", "moving_unreported", "late_document", "late_focus", "late_child"])
    func selectionInspectionRestoresItsOriginalPassiveFocus(profile: String) async throws {
        let f = try Fixture(fourTracks: profile == "moving_unreported")
        let originalFocus = f.strips[1]
        let moving = profile != "aligned" && profile != "unreported"
        let unreported = profile == "unreported" || profile == "moving_unreported"
        if !unreported {
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String,
                [moving ? f.strips[0] : originalFocus])
        }
        if moving {
            f.builder.setAttributeSettable(originalFocus, kAXFocusedAttribute as String, profile != "unsettable")
            f.focusRestorationAckOnly = profile == "ack_only"
            f.routingRead = { element, attribute in
                if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
                   f.focusRestorationWrites.isEmpty, !f.cleanupScopeInjected,
                   let selected = f.selections.last {
                    f.builder.setAttribute(f.app, attribute,
                        f.strips[profile == "moving_unreported" && selected == 1 ? 2 : selected])
                }
                if profile.hasPrefix("late_"), !f.cleanupScopeInjected, f.selections == [1, 0],
                   CFEqual(element, originalFocus), attribute == kAXNumberOfCharactersAttribute as String {
                    f.cleanupScopeInjected = true
                    if profile == "late_document" {
                        f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                    } else if profile == "late_focus" {
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.builder.element(1_965_999))
                    } else {
                        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
                    }
                }
            }
        }
        f.routingSelection = { index in
            guard !unreported else { return }
            let selected = moving ? f.strips[index] : f.strips[1 - index]
            f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [selected])
        }
        let body = try await inspect(f, scope: "selection")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        let effects = try #require(body["ui_effects"] as? [String: Any])
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites.isEmpty)
        if ["aligned", "moving", "unreported", "moving_unreported"].contains(profile) {
            if profile == "moving_unreported" {
                #expect(rows.isEmpty, "Restoring strip1 focus cannot prove header0 belongs to strip1")
            } else { #expect(rows.count == 1 && rows.first?["track_index"] as? Int == 0) }
            #expect(effects["restoration"] as? String == "restored")
            let finalFocus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
                kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
            #expect(CFEqual(finalFocus, originalFocus))
            #expect(f.focusRestorationWrites.count == (moving ? 1 : 0))
            if moving && !unreported {
                let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
                #expect(rows.first?["mixer_strip_ref"] as? String == strips[0]["mixer_strip_ref"] as? String,
                    "The actual selected child, not the inverse focus, identifies the selected header")
            }
        } else {
            #expect(rows.isEmpty)
            #expect(effects["restoration"] as? String != "restored")
            #expect(f.focusRestorationWrites.count == (profile == "ack_only" ? 1 : 0))
            if profile.hasPrefix("late_") { #expect(f.cleanupScopeInjected, "Reach the actual deciding inverse reads") }
        }
    }

    @Test("Selection challenge evidence cannot authorize an unselected peer's routing popup", arguments: ["input", "output"])
    func selectionChallengeDoesNotPromotePeerRoutingAuthority(kind: String) async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(), cache = StateCache()
            let mixerOwner = f.builder.element(1_974_101)
            f.builder.setRole(f.mixer, kAXLayoutAreaRole as String)
            f.builder.setAttribute(f.mixer, kAXDescriptionAttribute as String, "Mixer")
            f.builder.setRole(mixerOwner, kAXGroupRole as String)
            f.builder.setAttribute(mixerOwner, kAXDescriptionAttribute as String, "Mixer")
            f.builder.setChildren(mixerOwner, [f.mixer])
            f.builder.setChildren(f.window, [f.rail, mixerOwner, f.builder.element(1_965_720)])
            let peerInput = f.builder.element(1_974_100)
            f.builder.setButton(peerInput, description: kind == "input" ? "Bus 1" : "Stereo Output",
                help: kind == "input" ? "Input slot. Choose the channel strip input source." : "Output slot. Choose the channel strip output.",
                x: 0, y: 0, width: 1, height: 1)
            f.builder.setChildren(peerInput, [])
            f.builder.setActionNames(peerInput, [kAXPressAction as String])
            f.builder.setChildren(f.strips[0], f.builder.makeAXRuntime().children(f.strips[0]) + [peerInput])
            f.routingAction = { element, action in
                if CFEqual(element, peerInput), action == kAXPressAction as String { f.inputMenuPresses += 1 }
                return false
            }
            let body = try await inspect(f, cache: cache,
                domains: ["tracks", "strips", "associations", "routing"], scope: "selection")
            #expect(f.inputMenuPresses == 0, "The restored challenge is not a selected routing target")
            #expect(f.selections == [1, 0])
            let id = try #require(body["snapshot_id"] as? String, "Actual response: \(body)")
            let retained = try #require(await cache.retainedInspection(id: id))
            let population = try #require(retained.capture.freshPopulation)
            #expect(population.selectionAssociations.count == 1)
            let pair = try #require(population.selectionAssociations.first)
            #expect(CFEqual(pair.track.header, f.headers[0]) && CFEqual(pair.strip.strip, f.strips[1]))
            if kind == "input" {
                #expect(retained.capture.channelStrips[0].inputObservation?.source == "Bus 1")
                #expect(retained.capture.channelStrips[0].inputObservation?.state == .observedSource)
            } else { #expect(retained.capture.channelStrips[0].output == "Stereo Output") }
            #expect(population.checkedInputs.isEmpty)
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        }
    }

    @Test("Whole-header selection does not repeat full selection bookends before the same action")
    func wholeHeaderSelectionsAvoidRedundantBookends() async throws {
        let f = try Fixture(fourTracks: true)
        f.routingRead = { element, attribute in
            if attribute == kAXSelectedAttribute as String,
               f.headers.contains(where: { CFEqual($0, element) }) { f.wholeHeaderSelectionReads += 1 }
        }
        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 4 && f.selections == [1, 2, 3, 0])
        #expect(f.wholeHeaderSelectionReads <= 300,
            "Retain deciding ownership and selection checks without redundant pre-action full censuses: \(f.wholeHeaderSelectionReads)")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test("A later header's custody loss discards earlier pairs and prohibits further selection",
          arguments: ["document", "strip_replacement", "playing", "cancel"])
    func laterWholeInspectionLossCannotPublishEarlierPairs(_ fault: String) async throws {
        let f = try Fixture(fourTracks: true)
        f.routingSelection = { index in
            if index == 2 {
                switch fault {
                case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                case "strip_replacement": f.builder.setChildren(f.mixer, [f.strips[0], f.strips[1], f.strips[2]])
                case "playing": f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
                case "cancel": withUnsafeCurrentTask { $0?.cancel() }
                default: Issue.record("Unexpected fault")
                }
            }
        }
        let body = try await inspect(f)
        #expect(body["state"] as? String == "C")
        #expect(body["associations"] == nil)
        #expect(f.selections == [1, 2])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String != "restored")
    }

    @Test("A fresh changed focus can prove an alias of the original strip without treating unchanged focus as proof")
    func wholeHeaderAliasOfOriginalHasAnIndependentFocusTransition() async throws {
        let f = try Fixture(fourTracks: true)
        f.thirdSharesOriginalStrip = true
        let cache = StateCache(), registry = TargetRegistry()
        let body = try await inspect(f, cache: cache, registry: registry)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        let original = try #require(rows.first { $0["track_index"] as? Int == 0 })
        let alias = try #require(rows.first { $0["track_index"] as? Int == 2 })
        #expect(original["mixer_strip_ref"] as? String == alias["mixer_strip_ref"] as? String)
        #expect(rows.count == 4 && f.selections == [1, 2, 3, 0])
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let id = try #require(body["snapshot_id"] as? String)
        let retained = try #require(await cache.retainedInspection(id: id))
        let source = try #require(retained.capture.channelStrips[1].physicalBinding)
        let ref = try #require(retained.capture.mixerReference(at: 1))
        #expect(await cache.retainedMixerAssociation(reference: ref, source: source,
            snapshot: await registry.currentSnapshot) == nil,
            "An observed alias of the original strip must not acquire unique scalar actuation custody")
    }

    @Test("Returning an already focused strip proves restoration, not a new baseline association",
          arguments: [false, true])
    func finalChallengeAtOriginalFocusRequiresAnIndependentOriginalHeaderWitness(provedEarlier: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        f.thirdRetainsPreviousFocus = provedEarlier
        f.routingRead = { element, attribute in
            if f.selections.last == 3, CFEqual(element, f.app),
               attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
            }
        }
        let body = try await inspect(f)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = try #require(section["rows"] as? [[String: Any]])
        let expected: Set<Int> = provedEarlier ? [0, 1] : [1, 2, 3]
        #expect(Set(rows.compactMap { $0["track_index"] as? Int }) == expected)
        #expect(f.selections == (provedEarlier ? [1, 2, 0, 2, 3, 0] : [1, 2, 3, 0]))
        #expect(f.focusRestorationWrites.isEmpty)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test("Actual Mixer selected-child transitions can prove held pairs while keyboard focus stays elsewhere",
          arguments: [false, true])
    func mixerSelectedChildrenObservePairsWithoutInventingFocus(shared: Bool) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let mapping = [0, 3, shared ? 3 : 1, 2]
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, attribute, f.strips[1])
            }
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[f.selections.last ?? 0]]])
            }
        }
        let body = try await inspect(f)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = try #require(section["rows"] as? [[String: Any]])
        let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 4)
        for index in mapping.indices {
            let row = try #require(rows.first { $0["track_index"] as? Int == index })
            #expect(row["mixer_strip_ref"] as? String == strips[mapping[index]]["mixer_strip_ref"] as? String)
            #expect(row["source"] as? String == "held_exclusive_selection_selected_child")
        }
        #expect(f.focusRestorationWrites.isEmpty)
        #expect(f.selections == (shared ? [1, 2, 0, 2, 3, 0] : [1, 2, 3, 0]))
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        #expect(section["coverage"] as? String == "partial", "This does not certify global population")
    }

    @Test("Selection-scoped association uses a changed reciprocal Mixer child, not stationary keyboard focus",
          arguments: ["changed", "unchanged", "malformed", "retired"])
    func selectedScopeUsesTheActualMixerRelationshipWithoutChangingFocus(kind: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let mapping = [0, 3, 1, 2]
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, attribute, f.strips[1])
            }
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.selectedRelationshipReads += 1
                let selected = kind == "unchanged" ? 0 : mapping[f.selections.last ?? 0]
                f.builder.setAttribute(f.mixer, attribute,
                    kind == "malformed" ? [f.strips[0], f.strips[0]] : [f.strips[selected]])
                if kind == "retired", f.selections.last == 1 {
                    f.builder.setChildren(f.mixer, f.strips.filter { !CFEqual($0, f.strips[3]) })
                }
            }
        }
        let body = try await inspect(f, scope: "selection")
        #expect(f.selectedRelationshipReads > 0)
        let section = body["associations"] as? [String: Any] ?? [:]
        let rows = section["rows"] as? [[String: Any]] ?? []
        let effects = try #require(body["ui_effects"] as? [String: Any])
        #expect(f.focusRestorationWrites.isEmpty)
        if kind == "changed" {
            #expect(f.selections == [1, 0])
            #expect(effects["restoration"] as? String == "restored")
            #expect(rows.count == 1, "Actual registered capture: \(body)")
            let row = try #require(rows.first)
            let strips = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            #expect(row["track_index"] as? Int == 0)
            #expect(row["mixer_strip_ref"] as? String == strips[0]["mixer_strip_ref"] as? String)
            #expect(row["source"] as? String == "held_exclusive_selection_selected_child")
        } else {
            #expect(rows.isEmpty)
            if kind == "malformed" { #expect(f.selections.isEmpty) }
            if kind == "unchanged" {
                #expect(f.selections == [1, 0])
                #expect(effects["restoration"] as? String == "restored")
            }
            if kind == "retired" { #expect(f.selections == [1]) }
        }
    }

    @Test("Selection-scoped challenge uses a captured non-stack CF instead of a coupled stack header",
          arguments: ["healthy", "unknown", "only_stacks", "late_stack", "late_cf"])
    func selectedScopeAvoidsCoupledStackChallenges(kind: String) async throws {
        let f = try Fixture(fourTracks: true)
        f.fault = "coupled_stack"
        f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, false)
        f.builder.setAttribute(f.headers[1], kAXSelectedAttribute as String, true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[0])
        for index in [0, 2] {
            let disclosure = f.builder.element(1_965_880 + index)
            f.builder.setRole(disclosure, kAXDisclosureTriangleRole as String)
            f.builder.setAttribute(disclosure, kAXValueAttribute as String, NSNumber(value: 1))
            f.builder.setChildren(disclosure, [])
            f.builder.setChildren(f.headers[index], [disclosure])
        }
        let otherMetadata = f.builder.element(1_965_883)
        f.builder.setRole(otherMetadata, kind == "only_stacks" ? kAXDisclosureTriangleRole as String : kAXGroupRole as String)
        f.builder.setAttribute(otherMetadata, kAXValueAttribute as String, NSNumber(value: 1))
        f.builder.setChildren(otherMetadata, [])
        f.builder.setChildren(f.headers[3], [otherMetadata])
        let mapping = [1, 0, 3, 2]
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                if f.presentationCensusReads >= 2, !f.routingLateScopeInjected,
                   kind == "late_stack" || kind == "late_cf" {
                    f.routingLateScopeInjected = true
                    if kind == "late_stack" {
                        f.builder.setRole(otherMetadata, kAXDisclosureTriangleRole as String)
                    } else {
                        let replacement = f.builder.element(1_965_884)
                        f.builder.setRole(replacement, kAXLayoutItemRole as String)
                        f.builder.setAttribute(replacement, kAXTitleAttribute as String, "Duplicate")
                        f.builder.setAttribute(replacement, kAXSelectedAttribute as String, false)
                        f.builder.setChildren(replacement, [])
                        f.builder.setChildren(f.rail, [f.headers[0], f.headers[1], f.headers[2], replacement])
                    }
                }
                f.builder.setAttribute(f.app, attribute, f.strips[0])
            }
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[f.selections.last ?? 1]]])
            }
        }
        if kind == "unknown" {
            f.routingReadResult = { element, attribute in
                if CFEqual(element, otherMetadata), attribute == kAXRoleAttribute as String {
                    return .failure(.init(raw: AXError.cannotComplete.rawValue))
                }
                return nil
            }
        }
        let body = try await inspect(f, scope: "selection")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        if kind == "healthy" {
            #expect(f.selections == [3, 1], "The first header is an actual coupled stack, not a safe exclusive challenge")
            #expect(rows.count == 1, "Actual registered capture: \(body)")
            let row = try #require(rows.first)
            #expect(row["track_index"] as? Int == 1)
            #expect(row["source"] as? String == "held_exclusive_selection_selected_child")
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        } else {
            #expect(f.selections.isEmpty)
            #expect(rows.isEmpty)
            if kind.hasPrefix("late_") { #expect(f.routingLateScopeInjected) }
        }
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("Request-owned selected-child observation can enter from its exact nonediting rail without changing scalar entry",
          arguments: ["whole", "selection", "unchanged", "wrong_return"])
    func mixerSelectedChildrenCanEnterFromTheOriginalPassiveRail(profile: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let whole = profile == "whole"
        let mapping = [0, 3, 1, 2]
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, attribute, f.rail)
            }
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                let index = profile == "unchanged" ? 0
                    : (profile == "wrong_return" && f.selections == [1, 0] ? 1 : f.selections.last ?? 0)
                f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[index]]])
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let body = try await inspect(f, scope: whole ? "whole_project" : "selection")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.count == (whole ? 4 : profile == "selection" ? 1 : 0),
            "Only a changed-strip challenge and exact original return establish the selected source pair")
        if !rows.isEmpty {
            let stripRows = try #require((body["strips"] as? [String: Any])?["rows"] as? [[String: Any]])
            for index in (whole ? Array(mapping.indices) : [0]) {
                let row = try #require(rows.first { $0["track_index"] as? Int == index })
                #expect(row["mixer_strip_ref"] as? String == stripRows[mapping[index]]["mixer_strip_ref"] as? String)
                #expect(row["source"] as? String == "held_exclusive_selection_selected_child")
            }
            #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        }
        #expect(f.selections == (whole ? [1, 2, 3, 0] : [1, 0]))
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("Selection capture focuses only its exact selected child before population and restores the original rail")
    func selectionCapturePreparesItsSelectedChildFocusAndRestoresTheRail() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingRead = { element, attribute in
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.builder.setAttribute(f.mixer, attribute,
                    [f.selections.last == 1 ? f.strips[0] : f.strips[1]])
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.builder.element(1_965_710)), attribute == kAXValueAttribute as String,
               let focus = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String),
               CFEqual(focus as AnyObject, f.rail) {
                f.unstablePopulationNameReads += 1
                return .success("moving-\(f.unstablePopulationNameReads)" as NSString)
            }
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let population = try await OperationTraceContext.$current.withValue(context) {
            try await f.channel().readFreshSessionPopulation(
                request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                    allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(population.stable)
        #expect(population.selectionAssociations.count == 1)
        #expect(f.selections == [1, 0])
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        #expect(population.uiEffects.changed.contains("keyboard_focus"))
        #expect(population.uiEffects.changed.contains("keyboard_focus_restoration"))
        #expect(population.uiEffects.restoration == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
        let presentation = try #require(population.presentationBinding)
        let presentationFocus = try #require(presentation.focus)
        #expect(CFEqual(presentationFocus, f.rail),
            "The returned presentation must hold the restored original rail focus")
    }

    @Test("Selection capture uses its exact held Name plate when Logic acknowledges AXFocused without moving focus")
    func selectionCaptureFallsBackToItsExactSelectedNamePlate() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        try f.configureOriginalPlateClick()
        f.focusRestorationAckOnly = false
        f.selectedFocusAckOnly = true
        f.routingLevelMouse = try #require(f.routingFocusMouse)
        f.routingRead = { element, attribute in
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.builder.setAttribute(f.mixer, attribute,
                    [f.selections.last == 1 ? f.strips[0] : f.strips[1]])
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.builder.element(1_965_710)), attribute == kAXValueAttribute as String,
               let focus = f.builder.attributeValue(f.app, kAXFocusedUIElementAttribute as String),
               CFEqual(focus as AnyObject, f.rail) {
                f.unstablePopulationNameReads += 1
                return .success("moving-\(f.unstablePopulationNameReads)" as NSString)
            }
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let population = try await OperationTraceContext.$current.withValue(context) {
            try await f.channel().readFreshSessionPopulation(
                request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                    allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(population.stable)
        #expect(population.selectionAssociations.count == 1)
        #expect(f.routingFocusClickEvents == [.leftMouseDown, .leftMouseUp])
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        #expect(population.uiEffects.changed.contains("keyboard_focus"))
        #expect(population.uiEffects.changed.contains("keyboard_focus_restoration"))
        #expect(population.uiEffects.restoration == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("An unstable initial population still restores its prepared selected-child focus to the rail")
    func unstableSelectionPopulationRestoresItsPreparedRailFocus() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.builder.element(1_965_710)), attribute == kAXValueAttribute as String {
                f.unstablePopulationNameReads += 1
                return .success("moving-\(f.unstablePopulationNameReads)" as NSString)
            }
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let population = try await OperationTraceContext.$current.withValue(context) {
            try await f.channel().readFreshSessionPopulation(
                request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                    allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(!population.stable)
        #expect(population.selectionAssociations.isEmpty)
        #expect(f.selections.isEmpty, "An unstable baseline must not begin an association challenge")
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        #expect(population.uiEffects.restoration == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("Cancellation after selected-child preparation still restores the owned rail focus")
    func cancelledSelectionPopulationRestoresItsPreparedRailFocus() async throws {
        let f = try Fixture(withViewport: true)
        let cancelled = SagaAbandonFlag()
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.builder.element(1_965_710)),
               attribute == kAXValueAttribute as String,
               f.focusRestorationWrites.count == 1 {
                cancelled.set(true)
            }
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) }, cancellationRequested: { cancelled.value })
        do {
            _ = try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                        allowUINavigation: true),
                    fileReader: .unavailable, stoppingWhen: { cancelled.value })
            }
            Issue.record("The injected cancellation must interrupt the population read")
        } catch let error as SessionPopulationObservation.NavigationAcquisitionError {
            #expect(error.effects.restoration == "restored")
        }
        #expect(cancelled.value)
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("Cancellation immediately after selected-child AXFocused still restores the owned rail focus")
    func cancellationDuringSelectedChildFocusPreparationRestoresTheRail() async throws {
        let f = try Fixture(withViewport: true)
        let cancelled = SagaAbandonFlag()
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.routingSetter = { element, attribute, _ in
            guard CFEqual(element, f.strips[1]),
                  attribute == kAXFocusedAttribute as String else { return nil }
            f.focusRestorationWrites.append(element)
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, element)
            cancelled.set(true)
            return true
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true,
            ownsGate: { gate.stillOwns(claim) }, cancellationRequested: { cancelled.value })
        do {
            _ = try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                        allowUINavigation: true),
                    fileReader: .unavailable, stoppingWhen: { cancelled.value })
            }
            Issue.record("The injected cancellation must interrupt focus preparation")
        } catch let error as SessionPopulationObservation.NavigationAcquisitionError {
            #expect(error.effects.restoration == "restored")
        }
        #expect(cancelled.value)
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("An acknowledged selected-child focus that has not landed still fences the original rail")
    func unobservedSelectedChildFocusAcknowledgementStillFencesTheOriginalRail() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.selectedFocusAckOnly = true
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }

        let body = try await inspect(f, scope: "selection")

        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.isEmpty)
        #expect(f.focusRestorationWrites.count == 2,
            "The acknowledged selected-focus request owns an inverse duty even when its landing was not observed")
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("A delayed selected-child focus landing after the rail fence is restored again")
    func delayedSelectedChildFocusAfterTheRailFenceIsRestoredAgain() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.selectedFocusAckOnly = true
        let delayedLandingInjected = SagaAbandonFlag()
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String,
               f.focusRestorationWrites.count == 2, !delayedLandingInjected.value {
                delayedLandingInjected.set(true)
                f.builder.setAttribute(f.app, attribute, f.strips[1])
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }

        let body = try await inspect(f, scope: "selection")

        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.isEmpty)
        #expect(delayedLandingInjected.value)
        #expect(f.focusRestorationWrites.count == 3)
        if f.focusRestorationWrites.count == 3 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
            #expect(CFEqual(f.focusRestorationWrites[2], f.rail))
        }
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("A selected-child landing at a retained focus boundary is still restored",
          arguments: [5, 209])
    func delayedSelectedChildFocusDuringFencePreflightIsRestored(
        railMetadataCallback: Int
    ) async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, true)
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, true)
        f.selectedFocusAckOnly = true
        // Callback 5 lands inside the first post-write passive witness.
        // Callback 209 lands inside cleanup's original-rail preflight after
        // the selection-scope population's first 208 retained callbacks.
        let railReadsAfterAcknowledgement = (0..<railMetadataCallback).map { _ in SagaAbandonFlag() }
        let delayedLandingInjected = SagaAbandonFlag()
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                if f.focusRestorationWrites.count == 1,
                   let next = railReadsAfterAcknowledgement.first(where: { !$0.value }) {
                    next.set(true)
                    if railReadsAfterAcknowledgement.allSatisfy(\.value),
                       !delayedLandingInjected.value {
                        delayedLandingInjected.set(true)
                        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.strips[1])
                    }
                }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }

        let body = try await inspect(f, scope: "selection")

        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.isEmpty)
        #expect(delayedLandingInjected.value)
        #expect(f.focusRestorationWrites.count == 2)
        if f.focusRestorationWrites.count == 2 {
            #expect(CFEqual(f.focusRestorationWrites[0], f.strips[1]))
            #expect(CFEqual(f.focusRestorationWrites[1], f.rail))
        }
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        let focus: AXUIElement = try #require(AXHelpers.getAttribute(f.app,
            kAXFocusedUIElementAttribute as String, runtime: f.builder.makeAXRuntime()))
        #expect(CFEqual(focus, f.rail))
    }

    @Test("Selection population focus preparation requires both exact endpoints to be settable",
          arguments: ["rail", "selected_child"])
    func selectionPopulationFocusPreparationRequiresBothSettableEndpoints(missing: String) async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        f.builder.setAttribute(f.mixer, kAXSelectedChildrenAttribute as String, [f.strips[1]])
        f.builder.setAttributeSettable(f.rail, kAXFocusedAttribute as String, missing != "rail")
        f.builder.setAttributeSettable(f.strips[1], kAXFocusedAttribute as String, missing != "selected_child")
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute]
                .map({ $0 as String }).contains(attribute) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let population = try await OperationTraceContext.$current.withValue(context) {
            try await f.channel().readFreshSessionPopulation(
                request: .init(scope: .selection, domains: [.tracks, .strips, .associations],
                    allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(!population.uiEffects.attempted.contains("mixer_focus_acquisition"))
        #expect(f.focusRestorationWrites.allSatisfy { !CFEqual($0, f.strips[1]) },
                "A later association inverse may restore the rail, but preparation must not focus the child")
    }

    @Test("Passive rail entry refuses editing, unknown metadata and lost exact custody before navigation",
          arguments: ["text_role", "settable", "zero_insertion", "unreadable", "nil_metadata", "foreign_focus", "detached_rail", "retired_strip", "foreign_document", "missing_relationship"],
          ["whole_project", "selection"])
    func passiveRailSelectedChildEntryMustRetainExactNoneditingCustody(fault: String, scope: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        let mapping = [0, 3, 1, 2]
        let foreign = f.builder.element(1_965_998)
        f.builder.setRole(foreign, kAXGroupRole as String)
        f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
        if fault == "text_role" { f.builder.setRole(f.rail, kAXTextFieldRole as String) }
        if fault == "settable" { f.builder.setAttributeSettable(f.rail, kAXValueAttribute as String, true) }
        f.routingRead = { element, attribute in
            if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                f.builder.setAttribute(f.app, attribute, fault == "foreign_focus" ? foreign : f.rail)
            }
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                f.selectedChildrenReads += 1
                f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[f.selections.last ?? 0]]])
                if fault == "detached_rail" { f.builder.setChildren(f.window, [f.mixer]) }
                if fault == "retired_strip" { f.builder.setChildren(f.mixer, Array(f.strips.dropFirst())) }
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String,
               fault == "missing_relationship" { return .failure(.init(raw: AXError.noValue.rawValue)) }
            if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                if fault == "foreign_document" {
                    // Switch after the association has captured its original
                    // document, at the new rail-focus qualification itself.
                    f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                }
                if fault == "zero_insertion", attribute == kAXInsertionPointLineNumberAttribute as String {
                    return .success(NSNumber(value: 0))
                }
                if fault == "unreadable" { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                if fault == "nil_metadata" { return .success(nil) }
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            return nil
        }
        let body = try await inspect(f, scope: scope)
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []
        #expect(rows.isEmpty)
        #expect(f.selections.isEmpty, "An unknown/editor/foreign rail must not authorize a selection")
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("The final passive rail metadata read cannot authorize a retired selected strip")
    func passiveRailFinalMetadataMustRenewSelectedStripCustody() async throws {
        func fixture(injectAt: Int?) throws -> Fixture {
            let f = try Fixture(withViewport: true, fourTracks: true)
            let mapping = [0, 3, 1, 2]
            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, f.rail)
            f.routingRead = { element, attribute in
                if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                    f.builder.setAttribute(f.app, attribute, f.rail)
                }
                if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[f.selections.last ?? 0]]])
                }
            }
            f.routingReadResult = { element, attribute in
                if CFEqual(element, f.rail), [kAXValueAttribute, kAXSelectedTextAttribute,
                    kAXNumberOfCharactersAttribute, kAXInsertionPointLineNumberAttribute].map({ $0 as String }).contains(attribute) {
                    if attribute == kAXInsertionPointLineNumberAttribute as String {
                        f.cleanupTransportReads += 1
                        if f.selections.isEmpty, f.cleanupTransportReads == injectAt {
                            f.cleanupScopeInjected = true
                            // A retired AX child can retain its old parent and
                            // the Mixer's old selected-child attribute.
                            f.builder.setChildren(f.mixer, Array(f.strips.dropFirst()))
                        }
                    }
                    return .failure(.init(raw: AXError.noValue.rawValue))
                }
                return nil
            }
            f.routingSelection = { index in
                if index == 1, f.selections == [1] { f.cleanupTransportReadsAtWrite = f.cleanupTransportReads }
            }
            return f
        }
        let calibration = try fixture(injectAt: nil)
        let positive = try await inspect(calibration)
        #expect(((positive["associations"] as? [String: Any])?["rows"] as? [[String: Any]])?.count == 4)
        #expect(calibration.cleanupTransportReadsAtWrite > 0)
        let f = try fixture(injectAt: calibration.cleanupTransportReadsAtWrite)
        let body = try await inspect(f)
        #expect(f.cleanupScopeInjected, "Reach the actual final metadata read before the first action")
        #expect(f.selections.isEmpty, "A deciding rail metadata read must not authorize a retired selected strip")
        #expect(((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] ?? []).isEmpty)
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("The deciding selected-child read cannot outlive reference, editor, document or strip custody",
          arguments: ["reference", "document", "editor", "same_focus_editor", "retired_strip"])
    func mixerSelectedChildDecidingReadMustRemainOwned(fault: String) async throws {
        func observe(_ f: Fixture) async throws -> SessionPopulationObservation.FreshPopulation {
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            return try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                    fileReader: .unavailable,
                    navigationReferenceIsCurrent: { f.referenceCurrent }, stoppingWhen: { false })
            }
        }
        func fixture(injectAt: Int?) throws -> Fixture {
            let f = try Fixture(withViewport: true, fourTracks: true)
            let mapping = [0, 3, 1, 2]
            f.routingRead = { element, attribute in
                if CFEqual(element, f.app), attribute == kAXFocusedUIElementAttribute as String {
                    if !f.cleanupScopeInjected || fault != "editor" {
                        f.builder.setAttribute(f.app, attribute, f.strips[1])
                    }
                }
                if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    f.selectedChildrenReads += 1
                    f.builder.setAttribute(f.mixer, attribute, [f.strips[mapping[f.selections.last ?? 0]]])
                    if f.selections.isEmpty, f.selectedChildrenReads == injectAt {
                        f.cleanupScopeInjected = true
                        switch fault {
                        case "reference": f.referenceCurrent = false
                        case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                        case "editor":
                            let editor = f.builder.element(1_965_995)
                            f.builder.setRole(editor, kAXTextFieldRole as String)
                            f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                        case "same_focus_editor":
                            f.builder.setAttribute(f.strips[1], kAXNumberOfCharactersAttribute as String, 1)
                        case "retired_strip": f.builder.setChildren(f.mixer, f.strips.filter { !CFEqual($0, f.strips[0]) })
                        default: Issue.record("Unexpected fault")
                        }
                    }
                }
            }
            f.routingSelection = { index in
                if index == 1, f.selections == [1] { f.selectedChildrenReadsAtWrite = f.selectedChildrenReads }
            }
            return f
        }
        let calibration = try fixture(injectAt: nil)
        let positive = try await observe(calibration)
        #expect(positive.selectionAssociations.count == 4)
        #expect(calibration.selectedChildrenReadsAtWrite > 0)
        let f = try fixture(injectAt: calibration.selectedChildrenReadsAtWrite)
        let body = try await observe(f)
        #expect(f.cleanupScopeInjected)
        #expect(f.selections.isEmpty, "Lost custody at the actual deciding relationship read must prevent the first selection")
        #expect(body.selectionAssociations.isEmpty)
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("A focus-reading stop callback must precede the final selected-child action proof",
          arguments: ["reference", "document", "editor", "retired_strip"])
    func mixerSelectedChildStopReadCannotInvalidateTheFinalActionProof(fault: String) async throws {
        func observe(_ f: Fixture, injectAt: Int?) async throws -> SessionPopulationObservation.FreshPopulation {
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            return try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                    fileReader: .unavailable, navigationReferenceIsCurrent: { f.referenceCurrent },
                    stoppingWhen: {
                        f.associationStopReads += 1
                        if f.selections.isEmpty, f.associationStopReads == injectAt {
                            f.cleanupScopeInjected = true
                            switch fault {
                            case "reference": f.referenceCurrent = false
                            case "document": f.builder.setAttribute(f.window, kAXDocumentAttribute as String, "file:///tmp/Foreign.logicx")
                            case "editor":
                                let editor = f.builder.element(1_965_997)
                                f.builder.setRole(editor, kAXTextFieldRole as String)
                                f.builder.setAttribute(f.app, kAXFocusedUIElementAttribute as String, editor)
                            case "retired_strip": f.builder.setChildren(f.mixer, f.strips.filter { !CFEqual($0, f.strips[0]) })
                            default: Issue.record("Unexpected fault")
                            }
                        }
                        return false
                    })
            }
        }
        func fixture() throws -> Fixture {
            let f = try Fixture(withViewport: true, fourTracks: true)
            f.routingRead = { element, attribute in
                if CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String {
                    f.builder.setAttribute(f.mixer, attribute, [f.strips[f.selections.last ?? 0]])
                }
            }
            f.routingSelection = { index in
                if index == 1, f.selections == [1] { f.associationStopReadsAtWrite = f.associationStopReads }
            }
            return f
        }
        let calibration = try fixture()
        #expect(try await observe(calibration, injectAt: nil).selectionAssociations.count == 4)
        #expect(calibration.associationStopReadsAtWrite > 0)
        let f = try fixture()
        let body = try await observe(f, injectAt: calibration.associationStopReadsAtWrite)
        #expect(f.cleanupScopeInjected)
        #expect(f.selections.isEmpty)
        #expect(body.selectionAssociations.isEmpty)
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("Malformed or lost Mixer selected-child relationships cannot fall back to keyboard focus",
          arguments: ["malformed", "non_element", "empty", "multiple", "foreign", "wrong_parent", "unreadable", "lost_after_selection"])
    func mixerSelectedChildMustBeOneActualReciprocalHeldElement(fault: String) async throws {
        let f = try Fixture(withViewport: true, fourTracks: true)
        if fault == "unreadable" { f.fault = "selected_child_unreadable" }
        f.routingRead = { element, attribute in
            guard CFEqual(element, f.mixer), attribute == kAXSelectedChildrenAttribute as String else { return }
            f.selectedChildrenReads += 1
            let selected = f.strips[f.selections.last ?? 0]
            switch fault {
            case "malformed": f.builder.setAttribute(f.mixer, attribute, "not an array")
            case "non_element": f.builder.setAttribute(f.mixer, attribute, ["not an AX element"])
            case "empty": f.builder.setAttribute(f.mixer, attribute, [AXUIElement]())
            case "multiple": f.builder.setAttribute(f.mixer, attribute, [f.strips[0], f.strips[1]])
            case "foreign": f.builder.setAttribute(f.mixer, attribute, [f.builder.element(1_965_996)])
            case "wrong_parent":
                f.builder.setAttribute(selected, kAXParentAttribute as String, f.builder.element(1_965_996))
                f.builder.setAttribute(f.mixer, attribute, [selected])
            case "lost_after_selection":
                f.builder.setAttribute(f.mixer, attribute, f.selections.isEmpty ? [selected] : [AXUIElement]())
            default: break
            }
        }
        let gate = LogicMutationGate()
        let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
        defer { gate.release(claim) }
        let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
        let body = try await OperationTraceContext.$current.withValue(context) {
            try await f.channel().readFreshSessionPopulation(
                request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                fileReader: .unavailable, stoppingWhen: { false })
        }
        #expect(body.selectionAssociations.isEmpty)
        #expect(f.selectedChildrenReads > 0)
        #expect(f.selections == (fault == "lost_after_selection" ? [1] : []))
        #expect(f.focusRestorationWrites.isEmpty)
    }

    @Test("A header with unchanged focus remains unknown without discarding other independently proved pairs")
    func anUnprovedHeaderDoesNotInventAnAliasOrPoisonOtherProofs() async throws {
        let f = try Fixture(fourTracks: true)
        f.thirdRetainsPreviousFocus = true
        let body = try await inspect(f)
        let section = try #require(body["associations"] as? [String: Any])
        let rows = try #require(section["rows"] as? [[String: Any]])
        #expect(Set(rows.compactMap { $0["track_index"] as? Int }) == [0, 1, 3])
        let gaps = try #require(section["unresolved"] as? [[String: Any]])
        #expect(gaps.count == 1)
        #expect(gaps.first?["row"] as? Int == 2)
        #expect(gaps.first?["reason"] as? String == "selection_transition_not_observed")
        #expect(f.selections == [1, 2, 0, 2, 3, 0])
        #expect(section["coverage"] as? String == "partial")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test func aQualifiedAssociationReusesItsFreshPopulationPresentationBookends() async throws {
        let f = try Fixture()
        let body = try await inspect(f)
        let rows = try #require((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]])
        #expect(rows.count == 2 && f.selections == [1, 0])
        #expect(f.presentationCensusReads == 4, "Initial and restored populations already independently read the Mixer twice each; no separate view baseline is needed")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test func reusedPresentationCannotIgnoreTransportChangingAfterSelectionRestoration() async throws {
        let f = try Fixture()
        f.routingRead = { element, attribute in
            if f.selections == [1, 0], CFEqual(element, f.window), attribute == kAXHelpAttribute as String {
                f.builder.setAttribute(f.builder.element(1_965_721), kAXValueAttribute as String, 1)
            }
        }
        let body = try await inspect(f)
        #expect(f.selections == [1, 0])
        #expect(body["state"] as? String == "C" && body["associations"] == nil)
    }

    @Test(arguments: [false, true])
    func selectionInducedViewportDriftRestoresOnlyItsOriginalControl(bulk: Bool) async throws {
        let f = try Fixture(withViewport: true)
        f.useBulkReads = bulk
        f.fault = "selection_scroll"
        let body = try await inspect(f)
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites == [0.8], "restore the exact held scrollbar, not a new matching control")
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.8)
        #expect((body["associations"] as? [String: Any])?["rows"] as? [[String: Any]] != nil)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
        #expect(bulk ? f.batchReadCalls > 0 : f.batchReadCalls == 0)
        #expect(bulk ? f.reciprocalPathBatchCalls > 0 : f.reciprocalPathBatchCalls == 0)
    }

    @Test(arguments: ["Vertical Zoom", "수직 확대/축소"], [false, true])
    func selectionInducedZoomDriftCannotClaimRestoration(label: String, noEffect: Bool) async throws {
        let f = try Fixture(withViewport: true)
        f.useBulkReads = true
        f.builder.setRole(f.scroll, kAXSliderRole as String)
        f.builder.setAttribute(f.scroll, kAXDescriptionAttribute as String, label)
        f.fault = noEffect ? "scroll_no_effect" : "selection_scroll"
        let body = try await inspect(f)
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites == [0.8], "selection-owned zoom drift requires the original physical control's inverse")
        let restoration = try #require((body["ui_effects"] as? [String: Any])?["restoration"] as? String)
        if noEffect {
            #expect(restoration != "restored", "a successful AX write without exact zoom readback is not restoration")
            #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.1)
        } else {
            #expect(restoration == "restored")
            #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.8)
        }
    }

    @Test(arguments: ["Volume", "Pan", "Zoom", "Vertical Zoom calibration"])
    func viewportInverseCannotUseAnUnrelatedSliderDescription(label: String) async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setRole(f.scroll, kAXSliderRole as String)
        f.builder.setAttribute(f.scroll, kAXDescriptionAttribute as String, label)
        f.fault = "selection_scroll"
        _ = try await inspect(f)
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites.isEmpty, "neither generic zoom containment nor a musical slider authorizes a viewport write")
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.1)
    }

    @Test func malformedZoomDescriptionCannotBeTreatedAsAbsent() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setRole(f.scroll, kAXSliderRole as String)
        f.builder.setAttribute(f.scroll, kAXDescriptionAttribute as String, NSNumber(value: 42))
        f.fault = "selection_scroll"
        _ = try await inspect(f)
        #expect(f.selections.isEmpty, "a malformed successful description is not proof that an owned viewport control is absent")
        #expect(f.scrollWrites.isEmpty)
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.8)
    }

    @Test func anUnrelatedInspectorSliderCannotPreventOriginalZoomRestoration() async throws {
        let f = try Fixture(withViewport: true)
        f.builder.setRole(f.scroll, kAXSliderRole as String)
        f.builder.setAttribute(f.scroll, kAXDescriptionAttribute as String, "Vertical Zoom")
        let unrelated = f.builder.element(1_965_780)
        f.builder.setRole(unrelated, kAXSliderRole as String)
        f.builder.setAttribute(unrelated, kAXDescriptionAttribute as String, "Gain")
        f.builder.setChildren(unrelated, [])
        f.builder.setChildren(f.window, [f.rail, f.mixer, f.builder.element(1_965_720), f.scroll, unrelated])
        f.volatileSlider = unrelated
        f.fault = "selection_scroll"
        let body = try await inspect(f)
        #expect(f.selections == [1, 0], "do not abandon the owned selection because a non-viewport Inspector slider was redrawn")
        #expect(f.scrollWrites == [0.8])
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.8)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test func aSampledOriginalZoomRoleContradictionCannotBeRenewedAway() async throws {
        let calibration = try Fixture(withViewport: true)
        calibration.builder.setRole(calibration.scroll, kAXSliderRole as String)
        calibration.builder.setAttribute(calibration.scroll, kAXDescriptionAttribute as String, "Vertical Zoom")
        calibration.fault = "selection_scroll"
        _ = try await inspect(calibration)
        let firstValueRoleReads = try #require(calibration.zoomRoleReadsAtFirstValue)
        #expect(firstValueRoleReads >= 2)
        let f = try Fixture(withViewport: true)
        f.builder.setRole(f.scroll, kAXSliderRole as String)
        f.builder.setAttribute(f.scroll, kAXDescriptionAttribute as String, "Vertical Zoom")
        f.fault = "selection_scroll"
        // The last role read before this viewport value is the direct held
        // role check; the preceding read is its fresh complete census sample.
        f.zoomRoleFaultAtRead = firstValueRoleReads - 1
        let body = try await inspect(f)
        #expect(f.transientZoomRoleObserved)
        #expect(f.selections == [1])
        #expect(f.scrollWrites.isEmpty)
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test(arguments: ["unreadable", "malformed_children", "foreign_children", "malformed_parent"])
    func aFailedFreshReciprocalPathBatchCannotAuthorizeSelection(fault: String) async throws {
        let f = try Fixture()
        f.useBulkReads = true
        f.pathBatchFault = fault
        let body = try await inspect(f)
        #expect(f.reciprocalPathBatchCalls > 0, "exercise the original intermediate transport parent")
        #expect(f.selections.isEmpty, "do not reconstruct a failed physical reciprocal path")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]]
        #expect((rows ?? []).isEmpty, "no physical pairs without the original reciprocal path")
    }

    @Test(arguments: ["scroll_document", "scroll_focus", "scroll_replacement", "scroll_newer", "scroll_playback", "scroll_cancel"], [false, true])
    func decidingViewportLossCannotAuthorizeItsInverse(fault: String, bulk: Bool) async throws {
        let calibration = try Fixture(withViewport: true)
        calibration.useBulkReads = bulk
        calibration.fault = "selection_scroll"
        _ = try await inspect(calibration)
        #expect(calibration.scrollWrites == [0.8])
        let f = try Fixture(withViewport: true)
        f.useBulkReads = bulk
        f.fault = fault
        f.viewportFaultAtRead = calibration.inverseValueReadCount
        let body = try await inspect(f)
        #expect(f.viewportFaultInjected, "exercise the actual last deciding viewport-value read")
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites.isEmpty, "do not overwrite a newer view or act through lost control/document/focus custody")
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test func aSampledNonLibraryViewportReplacementCannotBeRenewedAway() async throws {
        let f = try Fixture(withViewport: true)
        let replacement = f.builder.element(1_965_741)
        f.builder.setRole(replacement, kAXScrollBarRole as String)
        f.builder.setAttribute(replacement, kAXValueAttribute as String, NSNumber(value: 0.1))
        f.builder.setChildren(replacement, [])
        f.fault = "selection_scroll"
        f.routingChildrenRead = { element in
            if f.selections.count == 2, CFEqual(element, f.window), !f.viewportFaultInjected {
                f.viewportFaultInjected = true
                f.builder.setChildren(f.window,
                    [f.rail, f.mixer, f.builder.element(1_965_720), replacement])
            }
        }
        f.routingReadResult = { element, attribute in
            if CFEqual(element, replacement), attribute == kAXValueAttribute as String {
                f.builder.setChildren(f.window,
                    [f.rail, f.mixer, f.builder.element(1_965_720), f.scroll])
                f.transientViewportReplacementRestored = true
                return .success(NSNumber(value: 0.1))
            }
            return nil
        }

        let body = try await inspect(f)

        #expect(f.viewportFaultInjected && f.transientViewportReplacementRestored,
            "Sample the replacement, then put the original control back before a retry")
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites.isEmpty)
        #expect(body["associations"] == nil,
            "A positive non-Library identity contradiction is permanent for this observation")
        #expect(body["state"] as? String == "C")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test func scrollbarAckWithoutReadbackDoesNotClaimRestoration() async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "scroll_no_effect"
        let body = try await inspect(f)
        #expect(f.scrollWrites == [0.8])
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.1)
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test func unwriteableOriginalScrollbarCannotAuthorizeAnInverse() async throws {
        let f = try Fixture(withViewport: true)
        f.fault = "selection_scroll"
        f.builder.setAttributeSettable(f.scroll, kAXValueAttribute as String, false)
        let body = try await inspect(f)
        #expect(f.selections == [1, 0])
        #expect(f.scrollWrites.isEmpty)
        #expect((f.builder.attributeValue(f.scroll, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 0.1)
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "not_restored")
    }

    @Test func decidingViewportReferenceRetirementCannotAuthorizeAnInverse() async throws {
        func observe(_ f: Fixture) async throws -> SessionPopulationObservation.FreshPopulation {
            let gate = LogicMutationGate()
            let claim = try #require(gate.tryAcquire(operation: "logic_project.inspect_session"))
            defer { gate.release(claim) }
            let context = OperationTraceContext(mutationGateAcquired: true, ownsGate: { gate.stillOwns(claim) })
            return try await OperationTraceContext.$current.withValue(context) {
                try await f.channel().readFreshSessionPopulation(
                    request: .init(domains: [.tracks, .strips, .associations], allowUINavigation: true),
                    fileReader: .unavailable,
                    navigationReferenceIsCurrent: { f.referenceCurrent }, stoppingWhen: { false })
            }
        }
        let calibration = try Fixture(withViewport: true)
        calibration.fault = "selection_scroll"
        let positive = try await observe(calibration)
        #expect(calibration.scrollWrites == [0.8])
        #expect(positive.selectionAssociations.count == 2)
        let f = try Fixture(withViewport: true)
        f.fault = "scroll_reference"
        f.viewportFaultAtRead = calibration.inverseValueReadCount
        let refused = try await observe(f)
        #expect(f.viewportFaultInjected && !f.referenceCurrent)
        #expect(f.selections == [1, 0], "all physical custody remains unchanged at reference retirement")
        #expect(f.scrollWrites.isEmpty, "renew the request's current-reference authority after deciding AX reads")
        #expect(refused.selectionAssociations.isEmpty)
        #expect(refused.uiEffects.restoration == "not_restored")
    }

    @Test(arguments: ["post_restore_selection_missing", "post_restore_selection_malformed"])
    func restoredPopulationCannotLoseOriginalSelectionReadback(fault: String) async throws {
        let f = try Fixture()
        f.fault = fault
        let body = try await inspect(f)
        #expect(f.selections == [1, 0], "the physical challenge and restoration must actually run")
        #expect(f.postRestoreSelectionFaults == 3, "Both restored-population bookends and final held ownership still consume the fault; the redundant view baseline is gone")
        #expect(body["associations"] == nil, "do not retain pairs after initial-vs-restored selection provenance changes")
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "stale_snapshot")
        #expect((body["ui_effects"] as? [String: Any])?["reason"] as? String == "association_population_moved")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test(arguments: ["header_name", "strip_name"])
    func decidingSelectionCannotPublishEarlierPresentation(fault: String) async throws {
        let f = try Fixture()
        f.fault = fault
        let body = try await inspect(f)
        #expect(f.selections == [1, 0], "the physical selection and restoration must actually run")
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "stale_snapshot")
        let navigationPerformed = try #require(body["navigation_performed"] as? Bool)
        #expect(navigationPerformed)
        #expect((body["ui_effects"] as? [String: Any])?["reason"] as? String == "association_population_moved")
        #expect((body["ui_effects"] as? [String: Any])?["restoration"] as? String == "restored")
    }

    @Test func aCurrentReferenceForAnotherLiveDocumentDoesNotSelect() async throws {
        try await FeatureFlags.withAdr002TargetRefForTests(true) {
            let f = try Fixture(), registry = TargetRegistry()
            let snapshot = await registry.currentSnapshot
            let descriptor = TargetDescriptor.project(name: "Other", filePath: "/tmp/Other.logicx", epoch: snapshot.projectEpoch)
            let reference = try #require(await registry.bind(kind: .project, descriptor: descriptor,
                fingerprint: descriptor.fingerprint, snapshot: snapshot))
            let body = try await inspect(f, registry: registry, projectRef: reference.rawValue)
            #expect(f.selections.isEmpty, "a registry-current reference must also match the actual held native document before UI writes")
            #expect(body["state"] as? String == "C")
            #expect(body["associations"] == nil)
        }
    }

    @Test(arguments: ["final_focus_document", "final_focus_window"], [0, 1])
    func finalDecidingFocusCannotMoveScopeBeforeForwardOrCleanupWrite(fault: String, phase: Int) async throws {
        let calibration = try Fixture()
        let positive = try await inspect(calibration)
        #expect((positive["associations"] as? [String: Any])?["rows"] != nil)
        let f = try Fixture()
        f.fault = fault
        f.scopeLossPhase = phase
        f.scopeLossRead = calibration.focusReadsBeforeWrite[phase]
        let body = try await inspect(f)
        #expect(f.scopeLossInjected, "exercise the actual final deciding focus read, not an earlier proxy")
        #expect(f.selections == (phase == 0 ? [] : [1]), "R965-ASSOC-C001: no write after the final focus read moved document/window scope")
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
    }

    @Test func navigationOptOutCannotSelectOrInventPairs() async throws {
        let f = try Fixture()
        let body = try await inspect(f, navigation: false)
        let section = try #require(body["associations"] as? [String: Any])
        #expect(section["rows"] == nil)
        #expect(section["coverage"] as? String == "unavailable")
        #expect(f.selections.isEmpty)
    }

    @Test(arguments: [-1.0, 2.0, 0.9, Double.nan, Double.infinity, -Double.infinity])
    func malformedSelectedValueCannotAuthorizeAssociationNavigation(value: Double) async throws {
        let f = try Fixture()
        f.builder.setAttribute(f.headers[0], kAXSelectedAttribute as String, NSNumber(value: value))
        let body = try await inspect(f)
        #expect(f.selections.isEmpty, "an unread selection cannot authorize a forward or restoration write")
        let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]]
        #expect(rows == nil, "non-Boolean numeric selection is not physical association evidence")
    }

    @Test(arguments: ["foreign_focus", "transient_foreign_focus", "document", "header_replacement", "strip_replacement", "playback", "transient_editor"], [false, true])
    func observedCustodyLossCannotAuthorizeAnotherSelection(fault: String, bulk: Bool) async throws {
        let f = try Fixture()
        f.useBulkReads = bulk
        f.fault = fault
        let body = try await inspect(f)
        #expect(f.selections == [1], "never rebind a replacement or overwrite a sampled foreign/editor state")
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
        if fault == "transient_foreign_focus" { #expect(f.transientForeignRead, "the actual optional focus-read seam must be exercised") }
        if fault == "foreign_focus" {
            #expect((body["ui_effects"] as? [String: Any])?["changed"] as? [String] == ["track_selection"],
                    "a deciding read observed actual selection even though its focus could not qualify a pair")
        }
    }

    @Test(arguments: ["no_op", "restore_foreign_focus"])
    func anAckWithoutACompleteRoundtripCannotPublishPairs(fault: String) async throws {
        let f = try Fixture()
        f.fault = fault
        let body = try await inspect(f)
        #expect(f.selections == (fault == "no_op" ? [1] : [1, 0]))
        #expect(body["associations"] == nil)
        #expect(body["state"] as? String == "C")
    }

    @Test(arguments: ["before_final_read", "during_final_read", "project_epoch", "occlusion"])
    func restoredSelectionStartsAFreshReadWithoutIgnoringItsBoundary(fault: String) async throws {
        let f = try Fixture(), cache = StateCache()
        let metadata = try PropertyListSerialization.data(fromPropertyList: ["NumberOfTracks": 2], format: .xml, options: 0)
        let fileReader = LogicProjectFileReader.Runtime(currentDocumentPath: { nil }, now: Date.init,
            readPlistData: { _ in metadata }, mtime: { _ in
                f.metadataReads += 1
                return Date(timeIntervalSince1970: Double(f.metadataReads % 2))
            }, sleep: { _ in
                // An actual awaited metadata retry deterministically delivers the
                // cache echo. No timed Task, sleep or synthetic boundary callback.
                if fault == "before_final_read", f.selections.isEmpty {
                    await cache.changeLevel(strip: 0, to: "-20.0")
                } else if fault == "during_final_read", f.selections.count == 2 {
                    await cache.changeLevel(strip: 0, to: "-20.0")
                } else if fault == "project_epoch", f.selections.isEmpty {
                    await cache.advanceProjectEpoch()
                } else if fault == "occlusion", f.selections.isEmpty {
                    await cache.updateAXOccluded(true); await cache.updateAXOccluded(false)
                }
            })
        let body = try await inspect(f, cache: cache, fileReader: fileReader)
        #expect(f.selections == [1, 0])
        if fault == "before_final_read" {
            let rows = (body["associations"] as? [String: Any])?["rows"] as? [[String: Any]]
            #expect(rows?.count == 2, "accept only a new full post-restoration read, never the earlier cache boundary")
            #expect(await cache.sectionRevision(.mixer) > 0, "the cache echo must actually occur")
        } else {
            #expect(body["associations"] == nil)
            #expect(body["state"] as? String == "C", "new read revision, project epoch and occlusion losses remain blocking")
        }
    }
}
