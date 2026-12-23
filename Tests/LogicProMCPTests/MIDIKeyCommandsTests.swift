import Foundation
import Testing
@testable import LogicProMCP

enum MockKeyCmdTransportError: Error {
    case sendFailed
}

private func manualValidationStoreURL(prefix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
        .appendingPathExtension("json")
}

private func decodeKeyCommandJSON(_ text: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
}

@Test func testKeyCommandMappingUndo() {
    let mapping = MIDIKeyCommandsChannel.mappingTable
    #expect(mapping["edit.bounce_in_place"] == 37)
}

@Test func testKeyCommandMappingCreateAudio() {
    let mapping = MIDIKeyCommandsChannel.mappingTable
    #expect(mapping["track.create_audio"] == 20)
}

@Test func testKeyCommandMappingToggleMixer() {
    let mapping = MIDIKeyCommandsChannel.mappingTable
    #expect(mapping["view.toggle_mixer"] == 50)
}

@Test func testKeyCommandAllMappingsUnique() {
    let mapping = MIDIKeyCommandsChannel.mappingTable
    let ccValues = Array(mapping.values)
    let uniqueValues = Set(ccValues)
    #expect(ccValues.count == uniqueValues.count, "Duplicate CC# found in mapping table")
}

@Test func testKeyCommandChannelExecute() async {
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport)

    let result = await channel.execute(operation: "edit.bounce_in_place", params: [:])
    #expect(result.isSuccess)

    let sent = await transport.sentBytes
    #expect(sent.count == 2) // CC on (0x7F) + CC off (0x00) release
    // CC 37 on CH 16 (0xBF = CC on ch 15 zero-indexed)
    #expect(sent[0][0] == 0xBF)
    #expect(sent[0][1] == 37)
    #expect(sent[0][2] == 0x7F)
    // Release
    #expect(sent[1][2] == 0x00)
}

@Test func testKeyCommandUnknownOperation() async throws {
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport)

    let result = await channel.execute(operation: "nonexistent.command", params: [:])
    #expect(!result.isSuccess)
    let body = decodeKeyCommandJSON(result.message)
    #expect(body["error"] as? String == "not_implemented")
    let hint = try #require(body["hint"] as? String)
    #expect(hint.contains("No MIDI Key Command mapping"))
    #expect(try #require(body["terminal"] as? Bool))
    #expect(body["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(body["human_intervention_required"] as? Bool)))
    #expect(body["human_intervention_requests"] as? Int == 0)
    #expect(body["human_dependent_transitions"] as? Int == 0)
    #expect(!(try #require(body["safe_to_retry"] as? Bool)))
    #expect(!(try #require(body["write_attempted"] as? Bool)))
    #expect(await transport.sentBytes.isEmpty)
}

@Test func testKeyCommandMappingIsNotEmpty() {
    let mapping = MIDIKeyCommandsChannel.mappingTable
    #expect(!mapping.isEmpty)
}

@Test func testKeyCommandHealthReflectsTransportReadiness() async throws {
    let store = ManualValidationStore(fileURL: manualValidationStoreURL(prefix: "keycmd-health"))
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport, approvalStore: store)

    let beforeStart = await channel.healthCheck()
    #expect(!(beforeStart.available))
    #expect(beforeStart.verificationStatus == .unavailable)

    try await channel.start()
    let afterStart = await channel.healthCheck()
    #expect(afterStart.available)
    #expect(afterStart.verificationStatus == .unattendedUnavailable)
    #expect(!(afterStart.ready))
    #expect(afterStart.detail.contains("unattended execution unavailable"))
    #expect(!(afterStart.detail.lowercased().contains("manual")))
    #expect(!(afterStart.detail.lowercased().contains("operator")))
    #expect(!(afterStart.detail.contains("--approve-channel")))
}

@Test func testKeyCommandApprovalDoesNotQualifyUnattendedExecution() async throws {
    let store = ManualValidationStore(fileURL: manualValidationStoreURL(prefix: "keycmd-approval"))
    let transport = MockKeyCmdTransport()
    let channel = MIDIKeyCommandsChannel(transport: transport, approvalStore: store)

    try await channel.start()
    let beforeApproval = await channel.healthCheck()
    #expect(!(beforeApproval.ready))

    try await store.approve(ManualValidationChannel.midiKeyCommands, note: "validated in Logic Pro")

    let afterApproval = await channel.healthCheck()
    #expect(!(afterApproval.ready))
    #expect(afterApproval.verificationStatus == .unattendedUnavailable)
    #expect(afterApproval.detail.contains("unattended execution unavailable"))
    #expect(!(afterApproval.detail.lowercased().contains("operator")))
}

@Test func testKeyCommandExecuteSurfacesTransportSendFailure() async throws {
    let transport = MockKeyCmdTransport()
    await transport.setSendError(.sendFailed)
    let channel = MIDIKeyCommandsChannel(transport: transport)

    let result = await channel.execute(operation: "edit.bounce_in_place", params: [:])

    #expect(!result.isSuccess)
    let body = decodeKeyCommandJSON(result.message)
    #expect(body["error"] as? String == "ax_write_failed")
    let hint = try #require(body["hint"] as? String)
    #expect(hint.contains("Failed to send key command"))
    #expect(try #require(body["terminal"] as? Bool))
    #expect(body["terminal_scope"] as? String == "mcp_request_only")
    #expect(!(try #require(body["human_intervention_required"] as? Bool)))
    #expect(body["human_intervention_requests"] as? Int == 0)
    #expect(body["human_dependent_transitions"] as? Int == 0)
    #expect(!(try #require(body["safe_to_retry"] as? Bool)))
    #expect(try #require(body["write_attempted"] as? Bool))
    #expect(await transport.sendAttempts == 1)
}

// MARK: - Mock

actor MockKeyCmdTransport: KeyCmdTransportProtocol {
    var sentBytes: [[UInt8]] = []
    var prepared = false
    var sendError: MockKeyCmdTransportError?
    var sendAttempts = 0
    var failOnSendAttempts: Set<Int> = []
    var forcedReadiness: KeyCmdTransportReadiness?

    func prepare() async throws {
        prepared = true
    }

    func sendPreparedLearn(_ bytes: [UInt8], stillArmed: @Sendable () -> Bool) throws {
        guard stillArmed() else { throw CancellationError() }
        try send(bytes)
    }

    func send(_ bytes: [UInt8]) throws {
        sendAttempts += 1
        if failOnSendAttempts.contains(sendAttempts) {
            throw MockKeyCmdTransportError.sendFailed
        }
        if let sendError {
            throw sendError
        }
        sentBytes.append(bytes)
    }

    func setSendError(_ error: MockKeyCmdTransportError?) {
        sendError = error
    }

    func setFailOnSendAttempts(_ attempts: Set<Int>) {
        failOnSendAttempts = attempts
    }

    func setReadiness(_ readiness: KeyCmdTransportReadiness?) {
        forcedReadiness = readiness
    }

    func readiness() async -> KeyCmdTransportReadiness {
        if let forcedReadiness {
            return forcedReadiness
        }
        if prepared {
            return KeyCmdTransportReadiness(available: true, detail: "Mock KeyCmd transport ready")
        }
        return KeyCmdTransportReadiness(available: false, detail: "Mock KeyCmd transport not prepared")
    }
}

@Test func bindingHistoryIsDiagnosticOnlyAndFilteredByIdentity() async throws {
    let url = manualValidationStoreURL(prefix: "binding-history")
    defer { try? FileManager.default.removeItem(at: url) }
    let store = MIDIKeyCommandBindingHistory(url: url) {
        .init(bundleID: "fixture", logicVersion: "fixture-version", presetSHA256: "fixture-preset")
    }
    let operation = "transport.toggle_metronome"
    let channel = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport(), history: store)
    try await channel.start()
    await channel.recordVerifiedBinding(operation: "edit.delete")
    #expect(!FileManager.default.fileExists(atPath: url.path))
    await channel.recordVerifiedBinding(operation: operation)
    #expect(store.operations == [operation])
    await channel.stop()

    let fresh = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport(), history: store)
    try await fresh.start()
    let ready = await fresh.isReady(operation: operation)
    #expect(!ready)
    let health = await fresh.healthCheck()
    #expect(health.detail.contains("Recorded bindings: 1"))
    #expect(!health.ready)
    var runtime = SetupDoctor.Runtime.production
    runtime.bindingHistory = store
    runtime.keyCommandsPresetStaged = { true }
    let check = SetupDoctor.keycmdReferenceCheck(runtime: runtime, profile: .keycmd)
    #expect(check.evidence["recorded_binding_count"] == "1")
    #expect(check.evidence["unattended_qualification"] == "unaffected")

    for (version, preset) in [("other", "fixture-preset"), ("fixture-version", "other")] {
        let changed = MIDIKeyCommandBindingHistory(url: url) {
            .init(bundleID: "fixture", logicVersion: version, presetSHA256: preset)
        }
        runtime.bindingHistory = changed
        let stale = SetupDoctor.keycmdReferenceCheck(runtime: runtime, profile: .keycmd)
        #expect(stale.evidence["recorded_binding_count"] == "0")
        let other = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport(), history: changed)
        try await other.start()
        let otherHealth = await other.healthCheck()
        #expect(otherHealth.detail.contains("Recorded bindings: 0"))
    }
    let unknown = MIDIKeyCommandBindingHistory(url: url) { nil }
    #expect(unknown.operations.isEmpty)

    let data = try Data(contentsOf: url)
    let record = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    for (key, value) in ["channel": 15, "cc": 97, "value": 0] {
        var invalid = record
        var rows = try #require(record["bindings"] as? [[String: Any]])
        rows[0][key] = value
        invalid["bindings"] = rows
        try JSONSerialization.data(withJSONObject: invalid).write(to: url)
        #expect(store.operations.isEmpty)
    }
    var foreign = record
    foreign["port"] = "another-source"
    try JSONSerialization.data(withJSONObject: foreign).write(to: url)
    #expect(store.operations.isEmpty)
    try Data("broken".utf8).write(to: url)
    #expect(store.operations.isEmpty)
}
