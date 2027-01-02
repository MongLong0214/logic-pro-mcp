import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #105: a verified goto_position/goto_bar must not ship the stale
/// "resulting playhead not read back" note — `finalizeGotoPositionResult`
/// performs an authoritative transport-state read-back and gates `verified`
/// on it, so the note (from the dialog keystroke channel) would contradict the
/// verdict. Also locks the faithful verified-vs-mismatch behavior.
@Suite("Issue105 goto note + verification")
struct Issue105GotoNoteTests {
    private static func transportState(_ position: String) -> TransportState {
        // Encode a real TransportState with the SAME .iso8601 strategy the dispatcher decodes
        // with. A hand-written fractional-seconds (".000Z") date fails strict .iso8601 decoding
        // on the CI Foundation and would turn a readable fixture into a fake failed read.
        var state = TransportState()
        state.position = position
        state.positionReadback = TransportPositionReadback(
            value: position,
            observedComponents: TransportPositionComponent.allCases
        )
        state.lastUpdated = Date(timeIntervalSince1970: 0)
        return state
    }

    private static func encodedTransportState(_ position: String) -> ChannelResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return .success(String(decoding: (try? encoder.encode(transportState(position))) ?? Data(), as: UTF8.self))
    }

    private actor SeekChannel: Channel, GotoPlaybackObserver {
        nonisolated let id = ChannelID.accessibility
        let scenario: String
        var writes: [String] = []
        var position: String
        var playing = false
        init(_ scenario: String) {
            self.scenario = scenario
            position = scenario == "wrong" ? "6.5" : "6.7"
        }
        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "seek") }
        func gotoPlaybackEvidence() -> GotoPlaybackEvidence {
            if scenario == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
            if scenario == "dialog" { return .unavailable("dialog_present") }
            if scenario == "switched" { return .unavailable("project_changed") }
            return .observed(maxima: [nil, scenario == "no_meter" ? nil : 7])
        }
        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            if operation == "transport.get_state" {
                var state = Issue105GotoNoteTests.transportState(position)
                state.positionReadback?.observedComponents = [.bar, .beat]
                state.isPlaying = playing || scenario == "playing"
                state.isRecording = scenario == "recording"
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                return .success(String(decoding: try! encoder.encode(state), as: UTF8.self))
            }
            writes.append(operation)
            switch operation {
            case "transport.play":
                playing = true
                if scenario == "cancel_after_play" { withUnsafeCurrentTask { $0?.cancel() } }
            case "transport.stop": playing = false
            case "transport.goto_position":
                guard params["position"] == "7.1.1.1" else { return .error("wrong target") }
                if scenario == "retry_refused" { return .error("second Go To refused") }
                if scenario == "cleared" { position = "7.1" }
                return Issue105GotoNoteTests.submitted
            default: return .error("unexpected write")
            }
            return .success(HonestContract.encodeStateA(extras: ["write_attempted": true]))
        }
    }

    private static var submitted: ChannelResult {
        .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: [
            "dialog_submission_attempted": true, "dialog_cleanup": "closed", "via": "dialog"]))
    }

    @Test(arguments: ["cleared", "still_wrong", "retry_refused", "cancel_after_play", "recording", "playing",
                      "dialog", "switched", "no_meter", "cancelled", "wrong", "recording_before"])
    func oneStoppedSeekRecovery(_ scenario: String) async throws {
        let channel = SeekChannel(scenario)
        let router = ChannelRouter()
        await router.register(channel)
        let result = await Task {
            var before = Self.transportState("11.2")
            before.positionReadback?.observedComponents = [.bar, .beat]
            before.isRecording = scenario == "recording_before"
            return await TransportDispatcher.finalizeGotoPositionResult(Self.submitted,
                requestedPosition: "7.1.1.1", beforeTransport: before, router: router, cache: StateCache())
        }.value
        let body = try #require(obj(result))
        let attempted = ["cleared", "still_wrong", "retry_refused"].contains(scenario)
        var expected = attempted || scenario == "cancel_after_play" ? ["transport.play", "transport.stop"] : []
        if attempted { expected.append("transport.goto_position") }
        #expect(await channel.writes == expected)
        #expect(body["state"] as? String == (scenario == "cleared" ? "A" : "B"))
        do {
            let held = (body["wind_offset_cleared"] as? String == "played briefly") == (scenario == "cleared")
            #expect(held)
        }
        if attempted { #expect(body["recovery_playback"] as? String == "played briefly") }
        let reasons = ["recording": "recording", "playing": "playing", "recording_before": "recording_before",
                       "dialog": "dialog_present", "switched": "project_changed", "cancelled": "cancelled",
                       "wrong": "not_one_unit_early", "no_meter": "meter_unavailable"]
        #expect(body["recovery_skipped"] as? String == reasons[scenario])
    }

    @Test(arguments: [("logic_transport", "goto_position"), ("logic_navigate", "goto_bar"),
                      ("logic_navigate", "goto_marker"), ("logic_midi", "mmc_locate"),
                      ("logic_project", "bounce")])
    func callerCancellationReachesDetachedSeek(tool: String, command: String) async {
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await LogicProServer.runWithDeadline(tool: tool, command: command) {
                toolTextResult(Task.isCancelled ? "cancelled" : "still running")
            }
        }.value
        #expect(text(result) == "cancelled")
    }

    @Test func dirtyProjectNeedsOnlyTheControlBarForRecovery() {
        let fixture = Issue1516ViewTests.Position(4, 4)
        let builder = fixture.b
        builder.setAttribute(fixture.window, "AXEdited", true)
        let meter = builder.element(8)
        builder.setRole(meter, kAXPopUpButtonRole as String)
        builder.setAttribute(meter, kAXValueAttribute, "4/4")
        builder.setChildren(fixture.bar, [fixture.group, fixture.play, meter])
        let logic = AXLogicProElements.Runtime(logicProPID: { 42 }, ax: builder.makeAXRuntime(appElement: fixture.app),
                                              focusedApplicationPID: { 42 })
        let read = TransportPositionReadback(value: "4.4", observedComponents: [.bar, .beat])
        let evidence = AccessibilityChannel.gotoPlaybackEvidence(in: fixture.window, runtime: logic)
        #expect(evidence.skipReason(read, requested: "5.1.1.1") == nil)
        let changed = AccessibilityChannel.gotoPlaybackEvidence(in: builder.element(9), runtime: logic)
        #expect(changed.skipReason(read, requested: "5.1.1.1") == "project_changed")
    }

    @Test func previousUnitUsesObservedPrecisionAndCurrentMeter() {
        func prior(_ from: String, _ to: String, _ limits: [Int?]) -> Bool {
            let read = TransportPositionReadback(value: from, observedComponents:
                Array(TransportPositionComponent.allCases.prefix(limits.count)))
            return GotoPlaybackEvidence.observed(maxima: limits).skipReason(read, requested: to) == nil
        }
        #expect(prior("8.2", "8.3.1.1", [nil, nil]))
        #expect(prior("8.3.6", "9.1.1.1", [nil, 3, 6]))
        #expect(prior("8.2.2.7", "8.2.2.8", [nil, nil, nil, nil]))
        #expect(!prior("8.2", "8.3.1.2", [nil, 3]))
        #expect(!prior("8.4", "8.5.1.1", [nil, 4]))
        #expect(!prior("8.4", "9.1.1.1", [nil, 5]))
        #expect(!prior("8.4", "9.1.1.1", [nil, nil]))
        #expect(!prior("8.2.3", "8.3.1.1", [nil, 4, 4]))
    }

    private actor StubTransportChannel: Channel {
        nonisolated let id: ChannelID = .accessibility
        let gotoResult: ChannelResult
        let readbackPosition: String
        let readbackResult: ChannelResult?
        let readbackPositions: [String]?
        let readbackResults: [ChannelResult]?
        private var readbackIndex = 0
        private var gotoExecutions = 0
        init(
            gotoResult: ChannelResult,
            readbackPosition: String,
            readbackResult: ChannelResult? = nil,
            readbackPositions: [String]? = nil,
            readbackResults: [ChannelResult]? = nil
        ) {
            self.gotoResult = gotoResult
            self.readbackPosition = readbackPosition
            self.readbackResult = readbackResult
            self.readbackPositions = readbackPositions
            self.readbackResults = readbackResults
        }
        func start() async throws {}
        func stop() async {}
        func healthCheck() async -> ChannelHealth { .healthy(detail: "stub") }
        func execute(operation: String, params: [String: String]) async -> ChannelResult {
            switch operation {
            case "nav.open_marker_list":
                return .success(HonestContract.encodeStateA(extras: ["already_open": true]))
            case "nav.get_markers":
                return .success(sharedMarkersJSON([MarkerState(id: 0, name: "Verse", position: "9.1.1.1")]))
            case "transport.goto_position":
                gotoExecutions += 1
                return gotoResult
            case "transport.get_state":
                let index = min(readbackIndex, max(0, (readbackResults?.count ?? readbackPositions?.count ?? 1) - 1))
                readbackIndex += 1
                if let readbackResults { return readbackResults[index] }
                if let readbackResult { return readbackResult }
                return Issue105GotoNoteTests.encodedTransportState(
                    readbackPositions?[index] ?? readbackPosition
                )
            default: return .error("unexpected: \(operation)")
            }
        }

        func readCount() -> Int { readbackIndex }
        func gotoExecutionCount() -> Int { gotoExecutions }
    }

    private func text(_ r: CallTool.Result) -> String {
        sharedToolText(r)
    }
    private func obj(_ r: CallTool.Result) -> [String: Any]? {
        sharedJSONObject(text(r))
    }

    /// The dialog channel's real State B output, including the historical note.
    private func notedDialogStateB(bar: Int) -> ChannelResult {
        .success(HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "requested": "\(bar).1.1.1",
                "via": "dialog",
                "note": "AppleScript dialog OK confirms keystroke send; resulting playhead not read back",
            ]
        ))
    }

    @Test("verified goto_position drops the contradictory readback note")
    func verifiedHasNoStaleNote() async throws {
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 1),
            readbackPosition: "1.1.1.1",
            readbackPositions: ["2.1.1.1", "1.1.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position", params: ["bar": .int(1)], router: router, cache: StateCache()
        )
        let resultIsError = result.isError ?? false
        #expect(!resultIsError)
        let o = try #require(obj(result))
        #expect((o["verified"] as? Bool)!)
        #expect(o["verification_source"] as? String == "transport_state")
        #expect(o["observed"] as? String == "1.1.1.1")
        #expect(o["note"] == nil, "verified envelope must not carry a 'not read back' note")
        #expect(!text(result).contains("not read back"))
    }

    @Test("goto_bar shares the same verified, note-free contract")
    func gotoBarNoteFree() async throws {
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 17),
            readbackPosition: "17.1.1.1",
            readbackPositions: ["1.1.1.1", "17.1.1.1"]
        ))
        let result = await NavigateDispatcher.handle(
            command: "goto_bar", params: ["bar": .int(17)], router: router, cache: StateCache()
        )
        let resultIsError = result.isError ?? false
        #expect(!resultIsError)
        let o = try #require(obj(result))
        #expect((o["verified"] as? Bool)!)
        #expect(!text(result).contains("not read back"))
    }

    @Test("mismatched readback fails closed as unverified State B")
    func mismatchFailsClosed() async throws {
        let router = ChannelRouter()
        // Requested bar 1 but the playhead landed at 1.2.1.1 (the #105 symptom).
        await router.register(StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 1),
            readbackPosition: "1.2.1.1",
            readbackPositions: ["2.1.1.1", "1.2.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position", params: ["bar": .int(1)], router: router, cache: StateCache()
        )
        let o = try #require(obj(result))
        #expect(!((o["verified"] as? Bool)!))
        #expect(o["observed"] as? String == "1.2.1.1")
        #expect(o["recovery_skipped"] as? String == "dialog_submission_unconfirmed")
        let resultIsError = result.isError ?? false
        #expect(resultIsError)
    }

    @Test("a late LCD update needs two matching observations and one dialog submission",
          arguments: [["5.1.1.1", "5.1.1.1"], ["4.4.4.240"], ["5.1.1.1", "4.4.4.240"]])
    func delayedPosition(samples: [String]) async throws {
        let router = ChannelRouter()
        let channel = StubTransportChannel(
            gotoResult: .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: [
                "dialog_submission_attempted": true, "dialog_cleanup": "closed"])),
            readbackPosition: "4.4.4.240", readbackPositions: ["19.4.4.240", "4.4.4.240"] + samples)
        await router.register(channel)
        let result = await TransportDispatcher.handle(
            command: "goto_position", params: ["bar": .int(5)], router: router, cache: StateCache())
        let body = try #require(obj(result))
        let settled = samples.last == "5.1.1.1"
        do {
            let held = body["verified"] as? Bool == settled
            #expect(held)
        }
        #expect(body["observed"] as? String == (settled ? "5.1.1.1" : "4.4.4.240"))
        #expect(await channel.gotoExecutionCount() == 1)
    }

    @Test("an unreadable suffix from real AX extraction cannot verify a four-component request")
    func partialAXPositionReadbackCannotReachStateA() async throws {
        // Source mutations: restore the historical four-level slider scan, restore the bar/beat
        // synthesizer `"\(barValue).\(beatValue).1.1"`, or compare `TransportState.position`
        // without its observed components in finalizeGotoPositionResult. The first misses the
        // measured Logic 12.3 topology; either latter mutation turns this partial AX readback into
        // false State A.
        let builder = FakeAXRuntimeBuilder()
        let app = builder.element(1050)
        let window = builder.element(1051)
        let controlBar = builder.element(1052)
        let positionOuter = builder.element(1053)
        let positionMiddle = builder.element(1054)
        let positionInner = builder.element(1055)
        let playheadPosition = builder.element(1056)
        let positionComponents = builder.element(1057)
        let barSlider = builder.element(1058)
        let beatSlider = builder.element(1059)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setChildren(window, [controlBar])
        builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
        // This is the measured six-level Control Bar topology from the Logic 12.3 locator
        // fixture: Control Bar → outer → middle → inner → Playhead Position → components → slider.
        let play = builder.element(1150), record = builder.element(1151)
        for (box, label) in [(play, "Play"), (record, "Record")] {
            builder.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            builder.setAttribute(box, kAXDescriptionAttribute as String, label)
            builder.setAttribute(box, kAXValueAttribute as String, NSNumber(value: false))
        }
        builder.setChildren(controlBar, [positionOuter, play, record])
        builder.setChildren(positionOuter, [positionMiddle])
        builder.setChildren(positionMiddle, [positionInner])
        builder.setChildren(positionInner, [playheadPosition])
        builder.setAttribute(playheadPosition, kAXRoleAttribute as String, kAXGroupRole as String)
        builder.setAttribute(playheadPosition, kAXDescriptionAttribute as String, "Playhead Position")
        builder.setChildren(playheadPosition, [positionComponents])
        builder.setChildren(positionComponents, [barSlider, beatSlider])
        builder.setAttribute(barSlider, kAXRoleAttribute as String, kAXSliderRole as String)
        builder.setAttribute(barSlider, kAXDescriptionAttribute as String, "Bar")
        builder.setAttribute(barSlider, kAXValueAttribute as String, NSNumber(value: 37))
        builder.setAttribute(beatSlider, kAXRoleAttribute as String, kAXSliderRole as String)
        builder.setAttribute(beatSlider, kAXDescriptionAttribute as String, "Beat")
        builder.setAttribute(beatSlider, kAXValueAttribute as String, NSNumber(value: 3))
        let runtime = builder.makeLogicRuntime(appElement: app)
        let extracted = AccessibilityChannel.defaultGetTransportState(runtime: runtime)

        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 37),
            readbackPosition: "37.3.1.1",
            readbackResult: extracted
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("37.3.1.1")],
            router: router,
            cache: StateCache()
        )

        let envelope = try #require(obj(result))
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(try #require(envelope["reason"] as? String) == "readback_unavailable")
        #expect(try #require(envelope["observed"] as? String) == "37.3")
        let observed = try #require(envelope["observed_position_components"] as? [String])
        let unobserved = try #require(envelope["unobserved_position_components"] as? [String])
        #expect(observed == ["bar", "beat"])
        #expect(unobserved == ["subdivision", "tick"])
    }

    @Test("unreadable six-level bar and beat sliders do not become observed zeroes")
    func unreadablePositionSlidersDoNotInventObservedComponents() throws {
        // Mutations this rejects, independently:
        // - restore `barValue = Int(extractSliderValue(slider, runtime: runtime) ?? 0)`: a missing
        //   Bar paired with a readable Beat would fabricate `0.3`.
        // - restore `beatValue = Int(extractSliderValue(slider, runtime: runtime) ?? 0)`: a
        //   readable Bar paired with an invalid Beat would fabricate `37.0`.
        func positionReadback(barValue: Any?, beatValue: Any?) throws -> TransportPositionReadback? {
            let builder = FakeAXRuntimeBuilder()
            let app = builder.element(1060)
            let window = builder.element(1061)
            let controlBar = builder.element(1062)
            let positionOuter = builder.element(1063)
            let positionMiddle = builder.element(1064)
            let positionInner = builder.element(1065)
            let playheadPosition = builder.element(1066)
            let positionComponents = builder.element(1067)
            let barSlider = builder.element(1068)
            let beatSlider = builder.element(1069)
            builder.setAttribute(app, kAXMainWindowAttribute as String, window)
            builder.setChildren(window, [controlBar])
            builder.setAttribute(controlBar, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(controlBar, kAXDescriptionAttribute as String, "Control Bar")
            let play = builder.element(1160), record = builder.element(1161)
            for (box, label) in [(play, "Play"), (record, "Record")] {
                builder.setAttribute(box, kAXRoleAttribute as String, kAXCheckBoxRole as String)
                builder.setAttribute(box, kAXDescriptionAttribute as String, label)
                builder.setAttribute(box, kAXValueAttribute as String, NSNumber(value: false))
            }
            builder.setChildren(controlBar, [positionOuter, play, record])
            builder.setChildren(positionOuter, [positionMiddle])
            builder.setChildren(positionMiddle, [positionInner])
            builder.setChildren(positionInner, [playheadPosition])
            builder.setAttribute(playheadPosition, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(playheadPosition, kAXDescriptionAttribute as String, "Playhead Position")
            builder.setChildren(playheadPosition, [positionComponents])
            builder.setChildren(positionComponents, [barSlider, beatSlider])
            builder.setAttribute(barSlider, kAXRoleAttribute as String, kAXSliderRole as String)
            builder.setAttribute(barSlider, kAXDescriptionAttribute as String, "Bar")
            builder.setAttribute(beatSlider, kAXRoleAttribute as String, kAXSliderRole as String)
            builder.setAttribute(beatSlider, kAXDescriptionAttribute as String, "Beat")
            if let barValue {
                builder.setAttribute(barSlider, kAXValueAttribute as String, barValue)
            }
            if let beatValue {
                builder.setAttribute(beatSlider, kAXValueAttribute as String, beatValue)
            }

            let extracted = AccessibilityChannel.defaultGetTransportState(
                runtime: builder.makeLogicRuntime(appElement: app)
            )
            let payload: String
            if case let .success(value) = extracted {
                payload = value
            } else {
                Issue.record("expected transport state extraction to encode successfully")
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                TransportState.self,
                from: try #require(payload.data(using: .utf8))
            ).positionReadback
        }

        #expect(try positionReadback(barValue: nil, beatValue: NSNumber(value: 3)) == nil)
        let unreadableBeatReadback = try positionReadback(
            barValue: NSNumber(value: 37), beatValue: "not-a-number"
        )
        let readableBarOnly = try #require(unreadableBeatReadback)
        #expect(readableBarOnly.value == "37")
        #expect(readableBarOnly.observedComponents == [.bar])
    }

    @Test("an unknown-target write is never promoted to verified by a matching playhead")
    func unknownInputTargetCannotBeVerifiedByACoincidentPlayhead() async throws {
        // The channel is honest when a global key may have gone elsewhere: State B with
        // `dialog_input_target: "unknown"` and `fallback_unsafe: true`. Finalize must not treat that
        // as "the write landed, now read it back" — if the playhead ALREADY showed the requested
        // position, a matching read proves nothing about this call.
        //
        // Concrete state: the read changed from 4.1.1.1 to 5.1.1.1, but Cmd+A may have gone to
        // another application before the child was killed. That transition is still insufficient
        // while the channel says the global input target was unknown.
        let unknownTargetEnvelope = HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "operation": "transport.goto_position",
                "method": "dialog",
                "requested": "5.1.1.1",
                "dialog_input_target": "unknown",
                "dialog_input_attempted": true,
                "write_attempted": true,
                "fallback_unsafe": true,
                "safe_to_retry": false,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(unknownTargetEnvelope),
            readbackPosition: "5.1.1.1",
            readbackPositions: ["4.1.1.1", "5.1.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )
        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["verification_withheld"] as? String) == "dialog_input_target")
        #expect(try #require(envelope["observed"] as? String) == "5.1.1.1")
    }

    // A post-Return title/reference loss is not an observed dialog closure. The channel carries
    // `fallback_unsafe`, and a matching playhead may predate this request, so finalization must
    // preserve State B rather than falsely certifying State A.
    @Test("an unidentified post-Return dialog is never verified by a coincident playhead")
    func postReturnUnidentifiedDialogCannotBeVerifiedByACoincidentPlayhead() async throws {
        let fallbackUnsafeEnvelope = HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "operation": "transport.goto_position",
                "method": "dialog",
                "requested": "5.1.1.1",
                "dialog_route_outcome": "dialog_submission_issued_cleanup_closed_false",
                "dialog_cleanup": "unobserved",
                "dialog_submission_attempted": true,
                "write_attempted": true,
                "fallback_unsafe": true,
                "safe_to_retry": false,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(fallbackUnsafeEnvelope),
            readbackPosition: "5.1.1.1",
            readbackPositions: ["4.1.1.1", "5.1.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )
        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["verification_withheld"] as? String) == "fallback_unsafe")
    }

    // Locks the `write_attempted_indeterminate` arm: even a measured pre/post transition is not
    // proof this call performed the write when the durable boundary itself was indeterminate.
    @Test("an indeterminate write boundary is never promoted to verified by a matching playhead")
    func indeterminateWriteBoundaryCannotBeVerifiedByACoincidentPlayhead() async throws {
        let indeterminateWriteBoundaryEnvelope = HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "operation": "transport.goto_position",
                "method": "dialog",
                "requested": "5.1.1.1",
                "dialog_input_attempted": true,
                "write_attempted": true,
                "write_attempted_indeterminate": true,
                "safe_to_retry": false,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(indeterminateWriteBoundaryEnvelope),
            readbackPosition: "5.1.1.1",
            readbackPositions: ["4.1.1.1", "5.1.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )
        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["verification_withheld"] as? String)
            == "write_attempted_indeterminate")
    }

    @Test("a complete pre/post playhead transition verifies an ordinary dialog envelope")
    func establishedInputTargetCanBeVerifiedByAnObservedPlayheadTransition() async throws {
        let establishedTargetEnvelope = HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "operation": "transport.goto_position",
                "method": "dialog",
                "requested": "5.1.1.1",
                "dialog_input_attempted": true,
                "write_attempted": true,
                "safe_to_retry": false,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(establishedTargetEnvelope),
            readbackPosition: "5.1.1.1",
            readbackPositions: ["4.1.1.1", "5.1.1.1"]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )

        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "A")
        #expect(try #require(envelope["verified"] as? Bool))
        #expect(envelope["verification_withheld"] == nil)
        #expect(try #require(envelope["observed_before"] as? String) == "4.1.1.1")
    }

    @Test("a matching post-read alone cannot prove a move", arguments: [true, false])
    func coincidentPreAndPostReadbacksCannotVerifyWriteEffect(hasBaseline: Bool) async throws {
        // Exercise the finalization property below the explicit dispatcher no-op.  A caller may
        // reach finalization after issuing a write even when both authoritative readings happen to
        // equal the request; that coincidence does not establish that this call moved anything.
        let ordinaryDialogEnvelope = HonestContract.encodeStateA(
            extras: [
                "operation": "transport.goto_position",
                "requested": "5.1.1.1",
                "write_attempted": true,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(ordinaryDialogEnvelope),
            readbackPosition: "5.1.1.1"
        ))

        let result = await TransportDispatcher.finalizeGotoPositionResult(
            .success(ordinaryDialogEnvelope),
            requestedPosition: "5.1.1.1",
            beforeTransport: hasBaseline ? Self.transportState("5.1.1.1") : nil,
            router: router,
            cache: StateCache()
        )

        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["verification_withheld"] as? String)
            == "observed_effect_unavailable")
    }

    private func seek(_ command: String, channel: StubTransportChannel) async -> CallTool.Result {
        let router = ChannelRouter()
        await router.register(channel)
        if command == "goto_position" {
            return await TransportDispatcher.handle(
                command: command, params: ["bar": .int(9)], router: router, cache: StateCache())
        } else {
            return await NavigateDispatcher.handle(
                command: command, params: command == "goto_bar" ? ["bar": .int(9)] : ["index": .int(0)],
                router: router, cache: StateCache())
        }
    }

    @Test func retryFindsTargetBeforeAnyWrite() async throws {
        let channel = StubTransportChannel(
            gotoResult: .error("already there"), readbackPosition: "",
            readbackResults: [.success("undecodable"), Self.encodedTransportState("9.1.1.1")]
        )
        let result = await seek("goto_bar", channel: channel)
        let body = try #require(obj(result))
        #expect(body["state"] as? String == "A")
        #expect(try #require(body["unchanged"] as? Bool))
        #expect(await channel.readCount() == 2)
        #expect(await channel.gotoExecutionCount() == 0)
    }

    @Test(arguments: ["goto_position", "goto_bar", "goto_marker"])
    func seekRetriesOnlyTheUnreadableBaseline(command: String) async throws {
        let channel = StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 9), readbackPosition: "",
            readbackResults: [.error("unavailable"), .success(seekBaselineJSON()), .success(seekBaselineJSON("9.1"))]
        )
        let result = await seek(command, channel: channel)
        let body = try #require(obj(result))
        #expect(body["state"] as? String == "A")
        #expect(body["observed_before"] as? String == "7.1")
        #expect(body["observed_before_position_components"] as? [String] == ["bar", "beat"])
        #expect(body["observed"] as? String == "9.1")
        #expect(await channel.readCount() == 3)
        #expect(await channel.gotoExecutionCount() == 1)
    }

    @Test(arguments: ["goto_position", "goto_bar", "goto_marker"])
    func seekRefusesBeforeWritingWhenTransportStaysUnreadable(command: String) async throws {
        let channel = StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 9), readbackPosition: "",
            readbackResults: [.error("unavailable"), .success("undecodable")]
        )
        let result = await seek(command, channel: channel)
        let body = try #require(obj(result))
        #expect(try #require(result.isError))
        #expect(body["state"] as? String == "C")
        #expect(body["error"] as? String == "readback_unavailable")
        #expect(body["pre_write_readback"] as? String == "transport_unavailable")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(await channel.readCount() == 2)
        #expect(await channel.gotoExecutionCount() == 0)
    }

    @Test("a failed post-write read says so, apart from a failed pre-write read")
    func failedPostWriteReadbackIsNamedInTheReply() async throws {
        // Qualification's follow-up read for a submitted-but-unread seek is allowed only when the
        // POST-write read failed. The reply must carry evidence specific to that read: the pre-write
        // read worked here (4.1.1.1), the immediate post-write read did not.
        let submittedDialogEnvelope = HonestContract.encodeStateB(
            reason: .readbackUnavailable,
            extras: [
                "requested": "5.1.1.1",
                "via": "dialog",
                "dialog_cleanup": "closed",
                "dialog_submission_attempted": true,
                "write_attempted": true,
            ]
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: .success(submittedDialogEnvelope),
            readbackPosition: "",
            readbackResults: [
                Self.encodedTransportState("4.1.1.1"),
                .error("post-write transport read failed"),
            ]
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )

        #expect(try #require(result.isError))
        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(try #require(envelope["reason"] as? String) == "readback_unavailable")
        #expect(try #require(envelope["verification_source"] as? String) == "transport_state")
        #expect(try #require(envelope["post_write_readback"] as? String) == "unavailable")
        #expect(envelope["verification_withheld"] == nil)
        #expect(envelope["observed"] == nil)
    }

    @Test("an already-observed requested position is an explicit no-write result")
    func alreadyAtRequestedPositionReturnsUnchangedWithoutOpeningTheDialog() async throws {
        // Mutation this rejects: remove the complete pre-read no-op branch. A post-read matching
        // the target after a dialog write would be coincidental; the honest shape is instead an
        // explicit observed no-op with no route execution.
        let channel = StubTransportChannel(
            gotoResult: .error("the dialog route must not run for an observed no-op"),
            readbackPosition: "5.1.1.1"
        )
        let router = ChannelRouter()
        await router.register(channel)
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("5.1.1.1")],
            router: router,
            cache: StateCache()
        )

        let envelope = try #require(obj(result))
        #expect(try #require(envelope["state"] as? String) == "A")
        #expect(try #require(envelope["verified"] as? Bool))
        #expect(try #require(envelope["unchanged"] as? Bool))
        #expect(!(try #require(envelope["write_attempted"] as? Bool)))
        #expect(await channel.gotoExecutionCount() == 0, "the no-op branch must not open the dialog")
    }

    @Test("the TransportState display default is never a goto_position observation")
    func unreadablePositionDefaultCannotReachStateA() async throws {
        // Source mutation: restore finalizeGotoPositionResult's old display-string equality check.
        // The legacy `"1.1.1.1"` display default without any readable AX position control must
        // never certify State A.
        var unreadableState = TransportState()
        unreadableState.lastUpdated = Date(timeIntervalSince1970: 0)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let unreadableResult = ChannelResult.success(
            String(decoding: try encoder.encode(unreadableState), as: UTF8.self)
        )
        let router = ChannelRouter()
        await router.register(StubTransportChannel(
            gotoResult: notedDialogStateB(bar: 1),
            readbackPosition: "",
            readbackResult: unreadableResult
        ))
        let result = await TransportDispatcher.handle(
            command: "goto_position",
            params: ["position": .string("1.1.1.1")],
            router: router,
            cache: StateCache()
        )

        let envelope = try #require(obj(result))
        #expect(!(try #require(envelope["verified"] as? Bool)))
        #expect(try #require(envelope["state"] as? String) == "B")
        #expect(try #require(envelope["reason"] as? String) == "readback_unavailable")
        #expect(envelope["observed"] == nil)
        #expect(envelope["observed_time_position"] == nil)
        let unobserved = try #require(envelope["unobserved_position_components"] as? [String])
        #expect(unobserved == ["bar", "beat", "subdivision", "tick"])
    }
}
