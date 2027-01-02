import ApplicationServices
import MCP
import Testing
@testable import LogicProMCP

struct Issue304SmartTempoModeTests {
    /// French Logic calls the menu item "Réglages du projet" and the window it opens "Réglages Projet".
    @Test(arguments: ["Project Settings", "프로젝트 설정", "プロジェクト設定", "Projekteinstellungen", "Ajustes del proyecto",
                      "Réglages Projet", "Impostazioni progetto", "Ajustes do projeto", "项目设置", "計畫案設定"])
    func theSettingsWindowIsKnownByItsOwnTitle(title: String) {
        #expect(AccessibilityChannel.isSettingsWindow("Song.logicx - " + title, of: "Song.logicx"))
        let other = AccessibilityChannel.isSettingsWindow("Other.logicx - " + title, of: "Song.logicx")
        #expect(!other)
    }

    @Test func invalidRegionRequests() async throws {
        let invalid: [[String: Value]] = [
            ["flex": .bool(true), "delete_flex_markers": .bool(true), "confirmed": .bool(true)],
            ["smart_tempo": .string("Off"), "delete_flex_markers": .string("true"), "confirmed": .bool(true)],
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

    @Test("a region whose help names no kind is taken by its Flex box, as in Italian; without it nothing is set", arguments: [true, false])
    func regionWithoutHelp(flexBox: Bool) async throws {
        let f = fixture()
        f.b.setAttribute(f.regions[0], "AXHelp", "Regione")
        if !flexBox { f.b.setAttribute(f.algorithm, "AXDescription", "Pitch Source") }
        let reply = try await visit(f, ["flex": "false", "confirmed": "true"])
        #expect(reply["state"] as? String == (flexBox ? "A" : "C"))
        #expect(f.b.attributeValue(f.algorithm, "AXValue") as? Int == (flexBox ? 0 : 1))
    }

    @Test(arguments: ["cancel", "false", "ok", "other", "stuck", "changed", "lost"])
    func manualFlexQuestion(_ trial: String) async throws {
        let f = fixture()
        let b = f.b
        let sheet = b.element(110_001), title = b.element(110_002), message = b.element(110_003)
        let cancel = b.element(110_004), ok = b.element(110_005)
        let korean = trial == "ok"
        let row = try #require(AXLocalePolicy.deleteManualFlexMarkers.labels.first {
            $0.hasPrefix(korean ? "수동 Flex" : "Delete Manual")
        })
        let lines = row.split(separator: "\n").map(String.init)
        b.setRole(sheet, "AXSheet")
        b.setRole(title, "AXStaticText")
        b.setRole(message, "AXStaticText")
        b.setAttribute(title, "AXValue", lines[0])
        b.setAttribute(message, "AXValue", trial == "other" ? "Another question" : lines[1])
        b.setRole(cancel, "AXButton")
        b.setRole(ok, "AXButton")
        b.setAttribute(cancel, "AXDescription", korean ? "취소" : "Cancel")
        b.setAttribute(ok, "AXDescription", korean ? "확인" : "OK")
        b.setChildren(sheet, [title, message, cancel, ok])
        let children = AXHelpers.getChildren(f.window, runtime: f.runtime.ax)
        f.choiceLands = false
        f.onChoice = { [weak f] in
            guard let f else { return }
            b.setChildren(f.window, children + [sheet])
            if trial == "lost" { f.select([]) }
        }
        let original = f.extraPress
        f.extraPress = { [weak f] element in
            guard let f, CFEqual(element, cancel) || CFEqual(element, ok) else { return original?(element) ?? false }
            #expect(trial != "other" && trial != "lost")
            #expect((CFEqual(element, ok) ? "OK" : "Cancel") == (korean ? "OK" : "Cancel"))
            if trial != "stuck" { b.setChildren(f.window, children) }
            if CFEqual(element, ok) || trial == "changed" { b.setAttribute(f.value, "AXValue", "Off") }
            return true
        }
        var params = ["smart_tempo": "Off", "confirmed": "true"]
        if korean || trial == "other" || trial == "lost" { params["delete_flex_markers"] = "true" }
        if trial == "false" { params["delete_flex_markers"] = "false" }
        let result = try await visit(f, params)
        let remains = AccessibilityChannel.PanelWatch.sheets(f.window, f.runtime.ax)?.count
        #expect(remains == (["stuck", "other", "lost"].contains(trial) ? 1 : 0))
        switch trial {
        case "ok":
            #expect(result["state"] as? String == "A")
            #expect(result["inverse_warning"] != nil)
            #expect((result["inverse"] as? [String: Any])?["smart_tempo"] as? String == "On")
        case "other":
            #expect(result["dialog_buttons"] as? [String] == ["Cancel", "OK"])
            #expect(result["dialog_texts"] as? [String] == [lines[0], "Another question"])
            #expect(result["state"] as? String == "B")
        case "stuck", "changed", "lost":
            #expect(result["state"] as? String == "B")
        default:
            #expect(result["state"] as? String == "C")
            #expect(result["reason"] as? String == "flex_markers_would_be_deleted")
            #expect(result["smart_tempo"] as? String == "On")
            #expect(result["inverse"] == nil)
            let hint = try #require(result["hint"] as? String)
            #expect(hint.contains("delete_flex_markers"))
        }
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
