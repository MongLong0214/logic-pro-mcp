import Foundation

/// Result of a channel operation.
///
/// What the router may do next follows from the case alone. The target could not be proved, or
/// this channel does not carry the operation: `notSent`, and another channel may be tried.
/// Anything else, a time-out, a refused press and a lost read included, may have reached Logic:
/// `error`, and the operation is not sent a second time.
enum ChannelResult: Sendable {
    case success(String)
    case error(String)
    case notSent(String)

    /// The same outcome with another message.
    func with(message: String) -> ChannelResult {
        switch self {
        case .success: return .success(message)
        case .error: return .error(message)
        case .notSent: return .notSent(message)
        }
    }

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .success(let msg), .error(let msg), .notSent(let msg): return msg
        }
    }
}

/// Health status of a channel.
enum ChannelVerificationStatus: String, Sendable {
    case runtimeReady = "runtime_ready"
    case unattendedUnavailable = "unattended_unavailable"
    case unavailable = "unavailable"
}

struct ChannelHealth: Sendable {
    let available: Bool
    let latencyMs: Double?
    let detail: String
    let verificationStatus: ChannelVerificationStatus

    var ready: Bool {
        available && verificationStatus == .runtimeReady
    }

    static func healthy(
        latencyMs: Double? = nil,
        detail: String = "OK",
        verificationStatus: ChannelVerificationStatus = .runtimeReady
    ) -> ChannelHealth {
        ChannelHealth(
            available: true,
            latencyMs: latencyMs,
            detail: detail,
            verificationStatus: verificationStatus
        )
    }

    static func unavailable(
        _ reason: String,
        verificationStatus: ChannelVerificationStatus = .unavailable
    ) -> ChannelHealth {
        ChannelHealth(
            available: false,
            latencyMs: nil,
            detail: reason,
            verificationStatus: verificationStatus
        )
    }
}

/// Identifies the communication channels available to the server.
enum ChannelID: String, Sendable, CaseIterable {
    case coreMIDI = "CoreMIDI"
    case accessibility = "Accessibility"
    case cgEvent = "CGEvent"
    case appleScript = "AppleScript"
    case mcu = "MCU"
    case midiKeyCommands = "MIDIKeyCommands"
    case scripter = "Scripter"
    /// #1906 Phase 2: Logic's TouchOSC control-surface plug-in, driven over UDP.
    case osc = "OSC"
}

/// Protocol that all communication channels conform to.
/// Each channel wraps a native macOS control mechanism.
protocol Channel: Actor {
    /// Which channel this is.
    nonisolated var id: ChannelID { get }

    /// Initialize the channel (create MIDI ports, AX refs, etc.)
    func start() async throws

    /// Tear down the channel.
    func stop() async

    /// Execute a named operation with parameters. Returns the result.
    func execute(operation: String, params: [String: String]) async -> ChannelResult

    /// Check if this channel is currently functional.
    func healthCheck() async -> ChannelHealth
}

/// A channel whose global health remains conservative but which can prove that one
/// particular operation is ready for unattended execution in this process.
enum OperationReadyExecution: Sendable {
    case notReady
    case executed(ChannelResult)
}

protocol OperationReadinessProviding: Channel {
    func isReady(operation: String) async -> Bool

    /// Recheck readiness inside the channel actor and retain an in-flight claim
    /// through execution. `beforeExecution` binds the claim to the router's
    /// current channel identity before the write boundary is committed.
    func executeIfReady(
        operation: String,
        params: [String: String],
        beforeExecution: @escaping @Sendable () async -> Bool
    ) async -> OperationReadyExecution
}

/// Shared surface for the two send-only "MIDI CC on channel 16" channels
/// (`ScripterChannel` + `MIDIKeyCommandsChannel`). Both push bytes through a
/// `KeyCmdTransportProtocol`. Their mapped Logic operations have neither
/// programmatic setup nor outcome readback, so transport readiness alone never
/// becomes unattended execution readiness. The channel-specific Log / health
/// *strings* stay in the concrete channels; only the channel-agnostic skeleton
/// lives here.
protocol KeyCmdCCChannel: Channel {
    nonisolated var transport: any KeyCmdTransportProtocol { get }
    nonisolated var approvalStore: any ManualValidationStoring { get }
}

extension KeyCmdCCChannel {
    /// Zero-indexed MIDI channel 16 (wire nibble 0x0F) shared by both
    /// send-only CC channels.
    static var midiChannel: UInt8 { 15 }

    /// Shared `prepare()` → `readiness()` startup. The concrete channel folds
    /// the returned readiness into its own pinned start-log line.
    func prepareTransportForStart() async throws -> KeyCmdTransportReadiness {
        try await transport.prepare()
        return await transport.readiness()
    }

    /// A published virtual port remains available to the raw-MIDI bypass, but
    /// mapped Logic operations stay unroutable. A legacy approval file is not
    /// programmatic setup or readback and therefore cannot change this result.
    func unattendedSendOnlyHealth(
        detail: @Sendable (KeyCmdTransportReadiness) -> String
    ) async -> ChannelHealth {
        let readiness = await transport.readiness()
        guard readiness.available else {
            return .unavailable(readiness.detail)
        }
        return .healthy(
            detail: detail(readiness),
            verificationStatus: .unattendedUnavailable
        )
    }
}
