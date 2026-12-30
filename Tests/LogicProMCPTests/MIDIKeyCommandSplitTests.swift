@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite struct MIDIKeyCommandSplitTests {
    typealias Split = MIDIKeyCommandSplit
    typealias History = MIDIKeyCommandBindingHistory
    static let preset = History.Identity(bundleID: "logic", logicVersion: "13", presetSHA256: "a")
    func makeHistory() -> History {
        History(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                identity: { MIDIKeyCommandSplitTests.preset })
    }

    func region(_ start: Int, _ end: Int, _ track: Int = 0) -> RegionScene.Region {
        .init(track: track, name: "Verse", help: "Region starts at \(start) bars and ends at \(end) bars, MIDI region.")
    }

    @Test func requiresExactTargetAndTwoContiguousHalves() throws {
        let target = region(1, 4), other = region(1, 2, 1)
        let scene = RegionScene(regions: [target, other], selected: [target])
        let split = try #require(Split(scene: scene, position: "2.1.1.1"))
        let full = RegionScene.Region(track: 0, name: "Verse", help:
            "Region starts at 1 bar  and ends at 4 bars , MIDI region. Contains MIDI note and controller events. ")
        #expect(Split(scene: .init(regions: [full], selected: [full]), position: "2.1.1.1") != nil)
        #expect(Split(scene: scene, position: "2.1") == nil)
        #expect(Split(scene: scene, position: "4.1.1.1") == nil)
        #expect(Split(scene: .init(regions: [target, other], selected: [target, other]), position: "2.1.1.1") == nil)
        #expect(Split(scene: .init(regions: [target, target], selected: [target]), position: "2.1.1.1") == nil)
        #expect(split.matches([region(1, 2), region(2, 4), other]))
        #expect(!split.matches([region(1, 3), region(3, 4), other]))
        #expect(!split.matches([region(1, 2), region(2, 4), region(2, 3, 1)]))
        #expect(!split.matches([region(1, 2), region(2, 4, 1), other]))
    }

    @Test func learnsOnlyTheExactEnglishRow() async throws {
        let entry = MIDIKeyCommandBindingCatalog.split
        #expect(MIDIKeyCommandsChannel.mappingTable[entry.operation] == 35)
        #expect(MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: "de-DE") == nil)
        let fixture = MIDILearnFixture()
        guard case .learnedAndObserved = await fixture.run(entry) else {
            Issue.record("split Learn failed")
            return
        }
        #expect(fixture.sends == [[0xBF, 35, 127]])
        let interrupted = MIDILearnFixture(.lostGate)
        guard case .failed = await interrupted.run(entry) else { Issue.record("lost ownership"); return }
        #expect(interrupted.sends.isEmpty)
    }

    @Test func rejectsWrongProjectEditorAndTextEntry() {
        let p = RegionEditCommandTests.Project(regions: [("Verse", 0, 1, 4, true)])
        let b = p.b
        let scroll = b.element(6), header = b.element(71), inner = b.element(72), outer = b.element(73)
        let legend = b.element(74), group = b.element(75), hidden = b.element(76)
        let horizontal = b.element(77), vertical = b.element(78)
        for split in [inner, outer, legend] { b.setAttribute(split, kAXRoleAttribute, kAXSplitGroupRole) }
        b.setAttribute(header, kAXRoleAttribute, kAXScrollAreaRole)
        b.setAttribute(group, kAXRoleAttribute, kAXGroupRole)
        b.setAttribute(hidden, kAXRoleAttribute, kAXCheckBoxRole)
        b.setAttribute(hidden, kAXDescriptionAttribute, AXLocalePolicy.trackHiddenViewControl.canonical)
        b.setAttribute(hidden, kAXWindowAttribute, p.window)
        b.setAttribute(hidden, kAXValueAttribute, 1)
        for bar in [horizontal, vertical] {
            b.setAttribute(bar, kAXRoleAttribute, kAXScrollBarRole)
            b.setAttribute(bar, kAXOrientationAttribute, CFEqual(bar, horizontal) ? kAXHorizontalOrientationValue : kAXVerticalOrientationValue)
            b.setAttribute(bar, kAXWindowAttribute, p.window)
            b.setAttribute(bar, kAXEnabledAttribute, 0)
            b.setAttribute(bar, kAXValueAttribute, 0)
        }
        for area in [scroll, p.content, header] {
            let rail = CFEqual(area, header)
            b.setAttribute(area, kAXPositionAttribute, axPoint(rail ? 0 : 200, 100))
            b.setAttribute(area, kAXSizeAttribute, axSize(rail ? 200 : 900, 200))
        }
        b.setChildren(p.window, [b.element(60), p.tracksArea])
        b.setChildren(p.tracksArea, [outer])
        b.setChildren(outer, [legend, inner])
        b.setChildren(legend, [group])
        b.setChildren(group, [hidden])
        b.setChildren(inner, [header, scroll])
        b.setChildren(header, [p.rail])
        b.setChildren(scroll, [p.content, horizontal, vertical])
        p.b.setAttribute(p.app, kAXFocusedWindowAttribute, p.window)
        p.b.setAttribute(p.window, kAXDocumentAttribute, "file:///tmp/Test.logicx")
        p.b.setAttribute(p.app, kAXFocusedUIElementAttribute, p.tracksArea)
        #expect(Split.tracksFocused(project: "/tmp/Test.logicx", runtime: p.runtime))
        #expect(Split.scene(p.runtime)?.selected.first?.track == 0)
        b.setAttribute(hidden, kAXValueAttribute, 0)
        #expect(Split.scene(p.runtime) == nil)
        b.setAttribute(hidden, kAXValueAttribute, 1)
        b.setAttribute(vertical, kAXEnabledAttribute, 1)
        #expect(Split.scene(p.runtime) == nil)
        b.setAttribute(vertical, kAXEnabledAttribute, 0)
        p.b.setAttribute(p.regions[0], kAXPositionAttribute, axPoint(230, 300))
        #expect(Split.scene(p.runtime) == nil)
        #expect(!Split.tracksFocused(project: "/tmp/Other.logicx", runtime: p.runtime))
        for element in [p.rail, p.b.element(20)] {
            p.b.setAttribute(p.app, kAXFocusedUIElementAttribute, element)
            #expect(!Split.tracksFocused(project: "/tmp/Test.logicx", runtime: p.runtime))
        }
    }

    @Test func defaultSetupDoesNotRequireOptionalSplitMapping() {
        let legacy = MIDIKeyCommandsChannel.mappingTable.filter { $0.key != "edit.split" }
        #expect(MIDIKeyCommandSetup.catalogMatches(legacy))
        #expect(!MIDIKeyCommandSetup.catalogMatches(legacy, checkingSplit: true))
        var conflicting = MIDIKeyCommandsChannel.mappingTable
        conflicting["edit.other"] = 35
        #expect(!MIDIKeyCommandSetup.catalogMatches(conflicting))
        #expect(!MIDIKeyCommandSetup.catalogMatches(conflicting, checkingSplit: true))
    }

    @Test func configuredCheckRetainsAllRows() async {
        let result = await MIDIKeyCommandSetup.run(consent: true, mode: .check, runtime: .init(
            inspect: { entries in .inspected(entries.map { _ in .matchingLabelUnverifiedSource }) },
            learn: { _ in .conflict(cleanupConfirmed: true, writeAttempted: false) },
            verifyBackgroundExecution: { _ in .noObservedEffect },
            recordVerifiedIfOwned: { _ in false }, permitsMutation: { true }), checkingSplit: true)
        let entries = MIDIKeyCommandBindingCatalog.checkEntries + [MIDIKeyCommandBindingCatalog.split]
        #expect(result == .checked(entries.map { .init(operation: $0.operation, inspection: .matchingLabelUnverifiedSource) }))
    }

    @Test(arguments: [false, true])
    func combinedApplyReportsPartialWrites(readable: Bool) async throws {
        let history = History(url: makeHistory().url, identity: { readable ? MIDIKeyCommandSplitTests.preset : nil })
        defer { try? FileManager.default.removeItem(at: history.url) }
        let router = ChannelRouter()
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport, history: history, logicPID: { 12 })
        await router.register(channel)
        await router.register(MetronomeReadback())
        _ = await router.startAll(deferMIDIGroup: false)
        let result = await OperationTraceContext.$current.withValue(OperationTraceContext(mutationGateAcquired: true)) {
            await SystemDispatcher.handle(
                command: "setup_midi_key_commands",
                params: ["consent": .string("true"), "mode": .string("apply")],
                router: router, cache: StateCache(), midiSplitProject: "/tmp/Test.logicx",
                midiKeyCommandApply: { _, entry in
                    if entry == MIDIKeyCommandBindingCatalog.split {
                        return .conflict(cleanupConfirmed: true, writeAttempted: false)
                    }
                    return await MIDILearnFixture().run(entry, channel: channel)
                })
        }
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "C")
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(readable ? bodyWriteAttempted : !bodyWriteAttempted)
        #expect(body["stage"] as? String == (readable ? "binding_conflict" : "binding_identity"))
        #expect(await transport.sendAttempts == (readable ? 5 : 0))
        let ready = await channel.isReady(operation: "transport.toggle_metronome")
        #expect(readable ? ready : !ready)
        #expect(!(await channel.isReady(operation: "edit.split")))
    }

    @Test func splitIdentityMustSurviveConfirmation() async throws {
        let entry = MIDIKeyCommandBindingCatalog.split
        guard case .learnedAndObserved(let proof) = await MIDILearnFixture().run(entry) else {
            Issue.record("missing proof")
            return
        }
        let current = MutableBox<History.Identity?>(nil)
        let history = History(url: makeHistory().url, identity: { current.value })
        defer { try? FileManager.default.removeItem(at: history.url) }
        let transport = MockKeyCmdTransport()
        let channel = MIDIKeyCommandsChannel(transport: transport, history: history, logicPID: { 12 })
        try await channel.start()
        #expect(!(await channel.rememberSplit(proof, pid: 12, identity: Self.preset)))
        current.value = Self.preset
        #expect(await channel.rememberSplit(proof, pid: 12, identity: Self.preset))
        let raw = await channel.execute(operation: "midi.send_cc.keycmd",
                                        params: ["channel": "15", "controller": "35", "value": "127"])
        #expect(!raw.isSuccess)
        #expect(await transport.sendAttempts == 0)
        let delivered = await channel.sendSplit(pid: 12, authorized: { true })
        let deliveredSuccessfully = try #require(delivered?.isSuccess)
        #expect(deliveredSuccessfully)
        current.value = .init(bundleID: "logic", logicVersion: "13", presetSHA256: "b")
        #expect(!(await channel.confirmSplit(pid: 12, authorized: { true })))
        #expect(history.operations.isEmpty)
        current.value = Self.preset
        let retry = await channel.sendSplit(pid: 12, authorized: { true })
        #expect(retry == nil)
    }

    @Test func noDirectSplitOrRetryAfterReleaseFailure() async throws {
        let transport = MockKeyCmdTransport()
        let history = makeHistory()
        defer { try? FileManager.default.removeItem(at: history.url) }
        let channel = MIDIKeyCommandsChannel(transport: transport, history: history, logicPID: { 12 })
        try await channel.start()
        let entry = MIDIKeyCommandBindingCatalog.split
        let direct = await channel.execute(operation: entry.operation, params: [:])
        #expect(!direct.isSuccess)
        let unbound = await channel.sendSplit(pid: 12, authorized: { true })
        #expect(unbound == nil)
        guard case .learnedAndObserved(let proof) = await MIDILearnFixture().run(entry) else {
            Issue.record("missing proof")
            return
        }
        #expect(await channel.rememberSplit(proof, pid: 12, identity: Self.preset))
        #expect(!(await channel.isReady(operation: entry.operation)))
        await transport.setFailOnSendAttempts([2])
        let result = await channel.sendSplit(pid: 12, authorized: { true })
        let json = try #require(result.flatMap { try? JSONSerialization.jsonObject(with: Data($0.message.utf8)) as? [String: Any] })
        let jsonWriteAttempted = try #require(json["write_attempted"] as? Bool)
        #expect(jsonWriteAttempted)
        let jsonSafeToRetry = try #require(json["safe_to_retry"] as? Bool)
        #expect(!jsonSafeToRetry)
        #expect(json["phase"] as? String == "release")
        let retry = await channel.sendSplit(pid: 12, authorized: { true })
        #expect(retry == nil)
        #expect(await transport.sentBytes == [[0xBF, 35, 127]])
        #expect(await transport.sendAttempts == 2)
    }

    @Test func checkAndRestartRevokeLearn() async throws {
        let pid = MutableBox<pid_t>(12)
        let history = makeHistory()
        defer { try? FileManager.default.removeItem(at: history.url) }
        try history.save(["transport.toggle_metronome"], for: Self.preset)
        let channel = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport(), history: history, logicPID: { pid.value })
        try await channel.start()
        let entry = MIDIKeyCommandBindingCatalog.split
        guard case .learnedAndObserved(let proof) = await MIDILearnFixture().run(entry) else {
            Issue.record("missing proof")
            return
        }
        #expect(await channel.rememberSplit(proof, pid: 12, identity: Self.preset))
        let sent = await channel.sendSplit(pid: 12, authorized: { true })
        let sentSuccessfully = try #require(sent?.isSuccess)
        #expect(sentSuccessfully)
        #expect(await channel.confirmSplit(pid: 12, authorized: { true }))
        #expect(await channel.isReady(operation: entry.operation))
        #expect(history.operations == ["transport.toggle_metronome", entry.operation])
        let health = await channel.healthCheck()
        #expect(health.detail.contains("Recorded bindings: 2 (history only)"))
        #expect(health.detail.contains("project-scoped Split"))
        #expect(!(await channel.isReady(operation: "transport.toggle_metronome")))
        let repeated = await channel.sendSplit(pid: 12, authorized: { true })
        let repeatedSuccessfully = try #require(repeated?.isSuccess)
        #expect(repeatedSuccessfully)
        #expect(await channel.confirmSplit(pid: 12, authorized: { true }))
        await channel.invalidateBinding(operation: entry.operation)
        let revoked = await channel.sendSplit(pid: 12, authorized: { true })
        #expect(revoked == nil)
        #expect(await channel.rememberSplit(proof, pid: 12, identity: Self.preset))
        pid.value = 13
        let stale = await channel.sendSplit(pid: 13, authorized: { true })
        #expect(stale == nil)
    }

    @Test func rejectsUnregisteredOverridesAndMalformedConfiguration() async throws {
        for path in ["", "relative.logicx", "/tmp/a/../b.logicx", "/tmp/file.mid"] {
            #expect(!Split.validProject(path))
        }
        let router = ChannelRouter()
        let setup = await SystemDispatcher.handle(
            command: "setup_midi_key_commands",
            params: ["consent": .string("true"), "mode": .string("apply"), "binding": .string("edit.split")],
            router: router, cache: StateCache())
        let edit = await EditDispatcher.handle(command: "split", params: ["midi_project": .string("/tmp/Test.logicx")],
                                               router: router, cache: StateCache())
        for result in [setup, edit] {
            let body = try #require(sharedJSONObject(sharedToolText(result)))
            #expect(body["error"] as? String == "invalid_params")
        }
    }

    @Test func configuredSplitNeverFallsBackToMenuWithoutLearn() async throws {
        let router = ChannelRouter()
        let menu = MockChannel(id: .accessibility)
        await router.register(menu)
        let result = await EditDispatcher.handle(command: "split", params: [:], router: router,
                                                 cache: StateCache(), midiSplitProject: "/tmp/Test.logicx")
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        let bodyWriteAttempted = try #require(body["write_attempted"] as? Bool)
        #expect(!bodyWriteAttempted)
        let bodyFallbackUnsafe = try #require(body["fallback_unsafe"] as? Bool)
        #expect(bodyFallbackUnsafe)
        #expect(await menu.executedOps.isEmpty)
    }

    @Test(arguments: ["verified", "selection_changed", "wrong_effect", "partial_position"])
    func onlyRequestedSplitCanCertifyTheLearn(_ outcome: String) async throws {
        let router = ChannelRouter()
        let transport = MockKeyCmdTransport()
        let history = makeHistory()
        defer { try? FileManager.default.removeItem(at: history.url) }
        let channel = MIDIKeyCommandsChannel(transport: transport, history: history, logicPID: { 12 })
        await router.register(channel)
        await router.register(MetronomeReadback())
        _ = await router.startAll(deferMIDIGroup: false)
        let target = region(1, 4)
        let original = RegionScene(regions: [target], selected: [target])
        let changed = RegionScene(regions: [target], selected: [])
        let halves = [region(1, 2), region(2, 4, outcome == "wrong_effect" ? 1 : 0)]
        let after = RegionScene(regions: halves, selected: halves)
        let reads = MutableBox([original, outcome == "selection_changed" ? changed : original, after])
        let context = OperationTraceContext(mutationGateAcquired: true)
        try await OperationTraceContext.$current.withValue(context) {
            let setup = await SystemDispatcher.handle(
                command: "setup_midi_key_commands",
                params: ["consent": .string("true"), "mode": .string("apply")],
                router: router, cache: StateCache(), midiSplitProject: "/tmp/Test.logicx",
                midiKeyCommandApply: { _, entry in await MIDILearnFixture().run(entry, channel: channel) })
            let body = try #require(sharedJSONObject(sharedToolText(setup)))
            #expect(body["bound_operations"] as? [String] == ["transport.toggle_metronome"])
            #expect(body["target_operation"] as? String == "edit.split")
            #expect(body["state"] as? String == "B")
            #expect(!(await channel.isReady(operation: "edit.split")))
            let result = await Split.run(project: "/tmp/Test.logicx", router: router, observation: {
                reads.value.isEmpty ? nil : (reads.value.removeFirst(), outcome == "partial_position" ? "2.1" : "2.1.1.1")
            })
            #expect((outcome == "verified") ? result.isSuccess : !result.isSuccess)
            let ready = await channel.isReady(operation: "edit.split")
            #expect((outcome == "verified") ? ready : !ready)
            if outcome == "partial_position" {
                let refusal = try #require(sharedJSONObject(result.message))
                #expect(refusal["stage"] as? String == "position_precision")
                let writeAttempted = try #require(refusal["write_attempted"] as? Bool)
                #expect(!writeAttempted)
            }
            let expected: [[UInt8]] = outcome == "selection_changed" || outcome == "partial_position"
                ? [[0xBF, 35, 127]] : [[0xBF, 35, 127], [0xBF, 35, 127], [0xBF, 35, 0]]
            let press: [[UInt8]] = [[0xBF, 98, 127], [0xBF, 98, 0]]
            let packets = [press[0]] + press + press + expected
            #expect(await transport.sentBytes == packets)
            #expect(await channel.isReady(operation: "transport.toggle_metronome"))
            _ = await SystemDispatcher.handle(
                command: "setup_midi_key_commands",
                params: ["consent": .string("true"), "mode": .string("check")],
                router: router, cache: StateCache(), midiSplitProject: "/tmp/Test.logicx",
                midiKeyCommandSetup: { _, _ in .checked([
                    .init(operation: "transport.toggle_metronome", inspection: .matchingLabelUnverifiedSource),
                    .init(operation: "edit.split", inspection: .missing),
                ]) })
            #expect(await channel.isReady(operation: "transport.toggle_metronome"))
            #expect(!(await channel.isReady(operation: "edit.split")))
        }
    }
}
