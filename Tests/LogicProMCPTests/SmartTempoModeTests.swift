import ApplicationServices
import MCP
import Testing
@testable import LogicProMCP

struct Issue304SmartTempoModeTests {
    @Test func invalidRegionRequests() async throws {
        let invalid: [[String: Value]] = [
            ["flex": .bool(false)], ["smart_tempo": .string("On")],
            ["flex": .string("false"), "confirmed": .bool(true)],
            ["smart_tempo": .string("On"), "confirmed": .bool(false)],
            ["flex": .bool(true), "smart_tempo": .string("On"), "confirmed": .bool(true)],
        ]
        for params in invalid {
            let result = await EditDispatcher.handle(command: "region_tempo", params: params,
                                                     router: ChannelRouter(), cache: StateCache())
            #expect(result.structuredContent?.objectValue?["error"]?.stringValue == "invalid_params")
        }
    }

    @Test func entrySpellings() {
        #expect(AccessibilityChannel.tempoEntry("Off (Ignore File Tempo)") == AXLocalePolicy.regionTempoOff)
        #expect(AccessibilityChannel.tempoEntry("끔(파일 템포 무시)") == AXLocalePolicy.regionTempoOff)
        for label in AXLocalePolicy.regionTempoEntries {
            for title in label.labels { #expect(AccessibilityChannel.tempoEntry(title) == label) }
        }
        #expect(AccessibilityChannel.tempoEntry("Align") == nil)
    }

    private func fixture(selected: Int = 1, audio: Bool = true) -> QuantizeSafetyFixture {
        let f = QuantizeSafetyFixture(selected: selected, titles: ["On", "Off", "Unknown"])
        let b = f.b
        let general = b.element(109_480), more = b.element(109_483), box = f.algorithm
        b.setAttribute(f.regions[0], "AXHelp", audio ? "Audio Region" : "MIDI Region")
        b.setAttribute(general, "AXValue", "Collapsed")
        b.setAttribute(more, "AXValue", "Collapsed")
        b.setRole(box, "AXCheckBox")
        b.setAttribute(box, "AXDescription", "Flex")
        b.setAttribute(box, "AXValue", 1)
        b.setAttribute(f.value, "AXDescription", "Smart Tempo")
        b.setAttribute(f.value, "AXValue", "On")
        b.setChildren(b.element(109_461), [b.element(109_462), b.element(109_464),
                                          general, box, more, f.value, b.element(109_481)])
        f.extraPress = { element in
            if CFEqual(element, box) {
                let old = b.attributeValue(box, "AXValue") as? Int
                b.setAttribute(box, "AXValue", old == 1 ? 0 : 1)
                return true
            }
            if CFEqual(element, general) || CFEqual(element, more) {
                let open = b.attributeValue(element, "AXValue") as? String == "Expanded"
                b.setAttribute(element, "AXValue", open ? "Collapsed" : "Expanded")
                return true
            }
            return false
        }
        f.onChoice = { [weak f] in
            guard let f else { return }
            b.setAttribute(f.value, "AXDescription", "Smart Tempo")
            if f.choiceLands { b.setAttribute(f.value, "AXValue", "Off") }
        }
        return f
    }

    private func visit(_ f: QuantizeSafetyFixture, _ params: [String: String] = [:],
                       stopped: Bool = true) async throws -> [String: Any] {
        let result = await AccessibilityChannel.regionTempo(params: params, runtime: f.runtime, timing: .immediate,
            transportStopped: { stopped }, popupCleaner: { _ in
                f.cleanups += 1
                f.showingMenu = false
                f.b.setChildren(f.app, [])
                return f.cleanupOutcome
            }, escape: { _ in Issue.record("unexpected Escape") })
        return try #require(decodedJSONObject(result.message))
    }

    @Test func regionReadAndFlexInverse() async throws {
        let f = fixture()
        let read = try await visit(f)
        let flex = try #require(read["flex"] as? Bool)
        #expect(flex)
        #expect(read["smart_tempo"] as? String == "On")
        for id in [109_480, 109_483] {
            #expect(f.b.attributeValue(f.b.element(id), "AXValue") as? String == "Collapsed")
        }
        for value in [false, true] {
            let result = try await visit(f, ["flex": String(value), "confirmed": "true"])
            #expect(result["state"] as? String == "A")
            do {
                let held = result["flex"] as? Bool == value
                #expect(held)
            }
            #expect(result["inverse"] as? [String: Bool] == ["flex": !value, "confirmed": true])
        }
        #expect(f.popupPresses == 0)
    }

    @Test func unreadAnalysisWindowsCannotVerifyFlex() async throws {
        let f = fixture()
        let press = f.extraPress
        f.extraPress = { [weak f] element in
            guard let f, press?(element) == true else { return false }
            if CFEqual(element, f.algorithm) { f.missNextWindowList = true }
            return true
        }
        let reply = try await visit(f, ["flex": "false", "confirmed": "true"])
        #expect(!f.missNextWindowList)
        #expect(reply["state"] as? String == "B")
        let restored = try #require(reply["sections_restored"] as? Bool)
        #expect(restored)
    }

    @Test func regionRefusals() async throws {
        let reply = try await visit(fixture(), stopped: false)
        #expect(reply["error"] as? String == "unsupported_state")
        for f in [fixture(selected: 0), fixture(selected: 2), fixture(audio: false)] {
            let reply = try await visit(f, ["smart_tempo": "Off", "confirmed": "true"])
            #expect(reply["state"] as? String == "C")
            #expect(f.popupPresses == 0)
        }
    }

    @Test(arguments: ["Off", "Unknown", "On + Align Bars", "lost", "mismatch"])
    func menuOwnershipAndInverse(_ trial: String) async throws {
        let f = fixture()
        if trial == "lost" { f.onOpen = { [weak f] in f?.select([]) } }
        if trial == "mismatch" { f.choiceLands = false }
        let title = ["lost", "mismatch"].contains(trial) ? "Off" : trial
        let reply = try await visit(f, ["smart_tempo": title, "confirmed": "true"])
        #expect(reply["entries"] as? [String] == ["On", "Off", "Unknown"])
        let closed = try #require(reply["popup_closed"] as? Bool)
        #expect(closed)
        #expect(!f.showingMenu)
        if trial == "Off" {
            #expect(reply["state"] as? String == "A")
            let attempted = try #require(reply["write_attempted"] as? Bool)
            #expect(attempted)
            #expect(reply["smart_tempo"] as? String == "Off")
            let inverse = try #require(reply["inverse"] as? [String: Any])
            #expect(inverse["smart_tempo"] as? String == "On")
        } else if trial == "mismatch" {
            #expect(reply["state"] as? String == "B")
        } else {
            #expect(reply["state"] as? String == "C")
            #expect(f.leafPresses == 0)
            #expect(f.cleanups == 1)
        }
    }
}

extension Issue304SmartTempoModeTests {
    @Test(arguments: ProjectTempoMode.allCases)
    func labelsAndReopenedReadback(_ requested: ProjectTempoMode) throws {
        let labels: AXLocalePolicy.LabelSet
        switch requested {
        case .keep: labels = AXLocalePolicy.keepProjectTempo
        case .adapt: labels = AXLocalePolicy.adaptProjectTempo
        case .autoMatch: labels = AXLocalePolicy.automaticProjectTempo
        }
        for label in labels.labels { #expect(ProjectTempoMode.displayed(label) == requested) }
        #expect(ProjectTempoMode.displayed(nil) == nil)
        #expect(ProjectTempoMode.autoMatch.parameter == "automatic")
        let initial: ProjectTempoMode = requested == .keep ? .adapt : .keep
        for existing in [true, false] {
            var actions: [String] = []
            var mode = initial
            let result = ProjectTempoMode.visit(requested: requested, alreadyOpen: existing, stopped: { true },
                open: { actions.append("open"); return true },
                read: { actions.append("read"); return mode },
                choose: { _, new in actions.append("choose"); mode = new; return true },
                close: { actions.append("close"); return true })
            let body = try #require(decodedJSONObject(result.message))
            #expect(body["state"] as? String == "A")
            #expect(body["mode"] as? String == requested.parameter)
            let inverse = try #require(body["inverse"] as? [String: Any])
            #expect(inverse["mode"] as? String == initial.parameter)
            let confirmed = try #require(inverse["confirmed"] as? Bool)
            #expect(confirmed)
            let expected = ["read", "choose", "close", "open", "read"]
            #expect(actions == (existing ? expected : ["open"] + expected + ["close"]))
        }
    }

    @Test func invalidWritesDoNotReachTheChannel() async throws {
        let invalid: [[String: Value]] = [
            ["mode": .string("keep")], ["confirmed": .bool(true)],
            ["mode": .string("autoMatch"), "confirmed": .bool(true)],
            ["mode": .string("adapt"), "confirmed": .string("true")],
            ["mode": .string("automatic"), "confirmed": .bool(false)],
        ]
        for params in invalid {
            let result = await ProjectDispatcher.handle(command: "tempo_mode", params: params,
                                                        router: ChannelRouter(), cache: StateCache())
            let error = try #require(result.isError)
            #expect(error)
            #expect(result.structuredContent?.objectValue?["error"]?.stringValue == "invalid_params")
        }
    }

    @Test func readOnlyAndTransportRefusal() throws {
        for existing in [true, false] {
            var actions: [String] = []
            func visit(_ stopped: Bool, _ requested: ProjectTempoMode?) -> ChannelResult {
                ProjectTempoMode.visit(requested: requested, alreadyOpen: existing, stopped: { stopped },
                    open: { actions.append("open"); return true }, read: { actions.append("read"); return .keep },
                    choose: { _, _ in actions.append("write"); return true },
                    close: { actions.append("close"); return true })
            }
            for request in [nil, ProjectTempoMode.adapt] {
                let refusal = try #require(decodedJSONObject(visit(false, request).message))
                #expect(refusal["error"] as? String == "unsupported_state")
                #expect(actions.isEmpty)
            }
            let reply = try #require(decodedJSONObject(visit(true, nil).message))
            #expect(reply["mode"] as? String == "keep")
            #expect(actions == (existing ? ["read"] : ["open", "read", "close"]))
        }
    }

    @Test func staleOrMissingSecondReadingIsUncertain() throws {
        for after in [nil, ProjectTempoMode.keep] {
            var reads = 0
            let result = ProjectTempoMode.visit(requested: .adapt, alreadyOpen: false, stopped: { true },
                open: { true }, read: { reads += 1; return reads == 1 ? .keep : after },
                choose: { _, _ in true }, close: { true })
            let body = try #require(decodedJSONObject(result.message))
            #expect(body["state"] as? String == "B")
            let attempted = try #require(body["write_attempted"] as? Bool)
            #expect(attempted)
        }
    }
}

@Test func settingsRequireDocumentOrUnambiguousTitle() {
    let a = "/a/Song.logicx", b = "/b/Song.logicx"
    #expect(!ProjectTempoMode.bound(pageDocument: b, to: a, matchingDocuments: [a]))
    #expect(!ProjectTempoMode.bound(pageDocument: nil, to: a, matchingDocuments: [a, b]))
    #expect(ProjectTempoMode.bound(pageDocument: a, to: a, matchingDocuments: [a, b]))
    #expect(ProjectTempoMode.bound(pageDocument: nil, to: a, matchingDocuments: [a]))
}

@Test func tempoDeadlineStillClosesOwnedPage() {
    let expired = SagaAbandonFlag(), reserved = SagaAbandonFlag()
    let end = ContinuousClock.now.advanced(by: .seconds(8))
    let context = OperationTraceContext(menuChoiceRefusal: { _, _ in expired.value ? .operationTimeout : nil },
        reserveMenuCleanup: { reserved.set(true) }, menuReadbackDeadline: { $0 && reserved.value ? end : nil })
    var dismissed = false
    OperationTraceContext.$current.withValue(context) {
        _ = ProjectTempoMode.visit(requested: .adapt, alreadyOpen: false, stopped: { true },
            open: { expired.set(true); return true }, read: { nil },
            choose: { _, _ in Issue.record("late choice"); return false },
            close: {
                dismissed = context.deadline == end && !OperationTraceContext.canPrepareMenu
                return true
            })
    }
    #expect(dismissed)
}
