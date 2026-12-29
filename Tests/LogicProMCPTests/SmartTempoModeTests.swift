import MCP
import Testing
@testable import LogicProMCP

struct Issue304SmartTempoModeTests {
    typealias Reading = AccessibilityChannel.RegionSelectionReading<Int>

    @Test func flexSelection() throws {
        let audio = RegionInfo(name: "MIDI", trackIndex: 0, startBar: 1, endBar: 3, kind: "audio", rawHelp: "Audio Region")
        var midi = audio
        midi.rawHelp = "MIDI Region"
        midi.trackIndex = 1
        var flags = [false, true]
        func read() -> Reading {
            Reading(scopeComplete: true, regions: [(0, audio, flags[0]), (1, midi, flags[1])])
        }
        let result = try #require(AccessibilityChannel.withFlexFollowSelection(
            before: read(), track: 0, startBar: 1, currentName: "MIDI", read: read,
            same: { $0 == $1 }, selected: { flags[$0] }, toggle: { i, _, _ in flags[i].toggle() },
            settle: {}, body: { _ in flags }))
        #expect(result.value == [true, false])
        #expect(result.selectionRestored)
        #expect(flags == [false, true])
        func target(_ reading: Reading, track: Int = 0) -> Int? {
            AccessibilityChannel.flexFollowTarget(in: reading, track: track, startBar: 1,
                                                   currentName: "MIDI", requireSelected: true)
        }
        #expect(target(read(), track: 1) == nil)
        flags[0] = true
        #expect(target(read()) == nil)
        #expect(target(Reading(scopeComplete: true, regions: [(0, audio, true), (2, audio, false)])) == nil)
        #expect(target(Reading(scopeComplete: false, regions: [(0, audio, true)])) == nil)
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
