import CoreMIDI
import Foundation

protocol VirtualPortManaging: Actor {
    func createSendOnlyPort(name: String) throws -> MIDIPortManager.MIDIPortPair
    func createBidirectionalPort(
        name: String,
        onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
    ) throws -> MIDIPortManager.MIDIPortPair
    func endpointCensus(name: String) -> VirtualMIDIEndpointCensus
    /// Takes one port away; the next creation makes new endpoints of the same name.
    func removePort(name: String)
}

extension VirtualPortManaging {
    func removePort(name: String) {}
}

extension VirtualPortManaging {
    /// Test-only and non-CoreMIDI implementations have no endpoint catalog.
    func endpointCensus(name: String) -> VirtualMIDIEndpointCensus {
        _ = name
        return .none
    }
}

enum MIDIPortMode: String, Sendable {
    case sendOnly = "send_only"
    case bidirectional
}

/// Manages multiple virtual MIDI port pairs for the MCP server.
/// Each channel (MCU, CoreMIDI, KeyCommands, Scripter) gets its own named port.
actor MIDIPortManager: VirtualPortManaging {
    /// CoreMIDI client and endpoint creation block a thread (behind the cross-process ownership
    /// lock, and whenever the MIDI server is slow). This actor runs on its own queue so that never
    /// holds a Swift concurrency thread the protocol handlers need (#1911).
    private let executorQueue = DispatchSerialQueue(label: "logic-pro-mcp.MIDIPortManager")
    nonisolated var unownedExecutor: UnownedSerialExecutor { executorQueue.asUnownedSerialExecutor() }

    struct Runtime: Sendable {
        let createClient: @Sendable (_ name: String, _ client: inout MIDIClientRef) -> OSStatus
        let createSource: @Sendable (_ client: MIDIClientRef, _ name: String, _ source: inout MIDIEndpointRef) -> OSStatus
        let createDestination: @Sendable (
            _ client: MIDIClientRef,
            _ name: String,
            _ destination: inout MIDIEndpointRef,
            _ onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
        ) -> OSStatus
        let disposeEndpoint: @Sendable (_ endpoint: MIDIEndpointRef) -> OSStatus
        let disposeClient: @Sendable (_ client: MIDIClientRef) -> OSStatus
        let endpointRuntime: VirtualMIDIEndpointRuntime
        let acquireOwnershipLock: @Sendable () -> VirtualMIDIEndpointOwnershipLock.Acquisition

        init(
            createClient: @escaping @Sendable (_ name: String, _ client: inout MIDIClientRef) -> OSStatus,
            createSource: @escaping @Sendable (_ client: MIDIClientRef, _ name: String, _ source: inout MIDIEndpointRef) -> OSStatus,
            createDestination: @escaping @Sendable (
                _ client: MIDIClientRef,
                _ name: String,
                _ destination: inout MIDIEndpointRef,
                _ onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
            ) -> OSStatus,
            disposeEndpoint: @escaping @Sendable (_ endpoint: MIDIEndpointRef) -> OSStatus,
            disposeClient: @escaping @Sendable (_ client: MIDIClientRef) -> OSStatus,
            endpointRuntime: VirtualMIDIEndpointRuntime,
            acquireOwnershipLock: @escaping @Sendable () -> VirtualMIDIEndpointOwnershipLock.Acquisition = {
                VirtualMIDIEndpointOwnershipLock.acquire()
            }
        ) {
            self.createClient = createClient
            self.createSource = createSource
            self.createDestination = createDestination
            self.disposeEndpoint = disposeEndpoint
            self.disposeClient = disposeClient
            self.endpointRuntime = endpointRuntime
            self.acquireOwnershipLock = acquireOwnershipLock
        }

        static let production = Runtime(
            createClient: { name, client in
                MIDIClientCreateWithBlock(name as CFString, &client) { notification in
                    Log.debug(
                        "MIDIPortManager notification: \(notification.pointee.messageID.rawValue)",
                        subsystem: "midi"
                    )
                }
            },
            createSource: { client, name, source in
                MIDISourceCreateWithProtocol(client, name as CFString, ._1_0, &source)
            },
            createDestination: { client, name, destination, onReceive in
                MIDIDestinationCreateWithProtocol(client, name as CFString, ._1_0, &destination, onReceive)
            },
            disposeEndpoint: { endpoint in
                MIDIEndpointDispose(endpoint)
            },
            disposeClient: { client in
                MIDIClientDispose(client)
            },
            endpointRuntime: .production
        )
    }

    private var client: MIDIClientRef = 0
    private var ports: [String: MIDIPortPair] = [:]
    private var isRunning = false
    private let runtime: Runtime

    init(runtime: Runtime = .production) {
        self.runtime = runtime
    }

    struct MIDIPortPair: Sendable {
        let name: String
        let source: MIDIEndpointRef       // MCP → Logic Pro
        let destination: MIDIEndpointRef?  // Logic Pro → MCP (nil for send-only)
        let mode: MIDIPortMode

        init(
            name: String,
            source: MIDIEndpointRef,
            destination: MIDIEndpointRef?,
            mode: MIDIPortMode? = nil
        ) {
            self.name = name
            self.source = source
            self.destination = destination
            self.mode = mode ?? (destination == nil ? .sendOnly : .bidirectional)
        }
    }

    /// Start the MIDI client.
    func start(readiness: StartupReadiness? = nil) throws {
        guard readiness?.isClosed != true, !isRunning else { return }
        // Core MIDI can take seconds here and cannot be stopped half way. A shutdown that runs out of time
        // meanwhile exits 1; this line and the one below tell that apart from a teardown that hangs.
        Log.info("MIDIPortManager: creating the MIDI client", subsystem: "midi")
        let status = runtime.createClient("LogicProMCP", &client)
        guard status == noErr else {
            throw MIDIPortError.clientCreationFailed(status)
        }
        isRunning = true
        Log.info("MIDIPortManager started (client: \(client))", subsystem: "midi")
    }

    /// Create a bidirectional port pair (source + destination).
    func createBidirectionalPort(
        name: String,
        onReceive: @escaping @Sendable (UnsafePointer<MIDIEventList>, UnsafeMutableRawPointer?) -> Void
    ) throws -> MIDIPortPair {
        guard isRunning else { throw MIDIPortError.notRunning }

        if let existing = try cachedPort(named: name, requestedMode: .bidirectional) {
            return existing
        }

        let ownershipLock = try acquireOwnershipLock(named: name)
        defer { ownershipLock.release() }
        try rejectForeignEndpoint(named: name)

        var source: MIDIEndpointRef = 0
        var status = runtime.createSource(client, name, &source)
        guard status == noErr else {
            throw MIDIPortError.sourceCreationFailed(name, status)
        }
        runtime.endpointRuntime.claimProcessOwnership(of: source)
        do {
            try assignStableUniqueID(to: source, name: name, kind: .source)
        } catch {
            _ = disposeOwnedEndpoint(source)
            throw error
        }

        var dest: MIDIEndpointRef = 0
        status = runtime.createDestination(client, name, &dest, onReceive)
        guard status == noErr else {
            _ = disposeOwnedEndpoint(source)
            throw MIDIPortError.destinationCreationFailed(name, status)
        }
        runtime.endpointRuntime.claimProcessOwnership(of: dest)
        do {
            try assignStableUniqueID(to: dest, name: name, kind: .destination)
        } catch {
            _ = disposeOwnedEndpoint(dest)
            _ = disposeOwnedEndpoint(source)
            throw error
        }

        let pair = MIDIPortPair(name: name, source: source, destination: dest, mode: .bidirectional)
        ports[name] = pair
        Log.info("Created bidirectional port: \(name) (src: \(source), dst: \(dest))", subsystem: "midi")
        return pair
    }

    /// Create a send-only port (source only, no destination).
    func createSendOnlyPort(name: String) throws -> MIDIPortPair {
        guard isRunning else { throw MIDIPortError.notRunning }

        if let existing = try cachedPort(named: name, requestedMode: .sendOnly) {
            return existing
        }

        let ownershipLock = try acquireOwnershipLock(named: name)
        defer { ownershipLock.release() }
        try rejectForeignEndpoint(named: name)

        var source: MIDIEndpointRef = 0
        let status = runtime.createSource(client, name, &source)
        guard status == noErr else {
            throw MIDIPortError.sourceCreationFailed(name, status)
        }
        runtime.endpointRuntime.claimProcessOwnership(of: source)
        do {
            try assignStableUniqueID(to: source, name: name, kind: .source)
        } catch {
            _ = disposeOwnedEndpoint(source)
            throw error
        }

        let pair = MIDIPortPair(name: name, source: source, destination: nil, mode: .sendOnly)
        ports[name] = pair
        Log.info("Created send-only port: \(name) (src: \(source))", subsystem: "midi")
        return pair
    }

    private func cachedPort(named name: String, requestedMode: MIDIPortMode) throws -> MIDIPortPair? {
        guard let existing = ports[name] else { return nil }
        guard existing.mode == requestedMode else {
            throw MIDIPortError.modeConflict(name: name, existing: existing.mode, requested: requestedMode)
        }
        Log.info("Reusing existing port: \(name)", subsystem: "midi")
        return existing
    }

    /// Get an existing port by name.
    func getPort(name: String) -> MIDIPortPair? {
        ports[name]
    }

    /// Report a new CoreMIDI observation for every caller. A past conflict or
    /// past empty read is not returned as if it were current endpoint state.
    func endpointCensus(name: String) -> VirtualMIDIEndpointCensus {
        currentCensus(named: name)
    }

    /// Number of active ports.
    var portCount: Int { ports.count }

    func removePort(name: String) {
        guard let pair = ports.removeValue(forKey: name) else { return }
        let sourceDisposed = disposeOwnedEndpoint(pair.source)
        if let dest = pair.destination {
            _ = disposeOwnedEndpoint(dest)
        }
        if !sourceDisposed {
            Log.warn(
                "Could not dispose source for port '\(name)'; retaining process ownership until a successful disposal",
                subsystem: "midi"
            )
        }
        Log.info("Disposed port: \(name)", subsystem: "midi")
    }

    /// Stop and dispose all ports.
    func stop() {
        for name in Array(ports.keys) { removePort(name: name) }
        if client != 0 {
            _ = runtime.disposeClient(client)
            client = 0
        }
        isRunning = false
        Log.info("MIDIPortManager stopped", subsystem: "midi")
    }

    private func currentCensus(named name: String) -> VirtualMIDIEndpointCensus {
        runtime.endpointRuntime.census(named: name)
    }

    private func rejectForeignEndpoint(named name: String) throws {
        let census = currentCensus(named: name)
        guard census.isObserved,
              let endpointCount = census.endpointCount,
              census.hasForeignEndpoint != nil else {
            Log.warn(
                "Virtual MIDI port '\(name)' census is unknown; skipping creation (\(census.reason ?? "no reason supplied"))",
                subsystem: "midi"
            )
            throw MIDIPortError.censusUnknown(name: name, census: census)
        }
        guard !census.hasForeignConflict else {
            // The first instance to start owns the ports. A later instance runs
            // degraded and cannot use this MIDI port; if the owner exits, this
            // process does not take over because it created nothing. Restart it.
            Log.warn(
                "Virtual MIDI port '\(name)' is owned by another instance or is stale; skipping creation "
                    + "(\(endpointCount) matching endpoint(s))",
                subsystem: "midi"
            )
            throw MIDIPortError.foreignEndpointConflict(name: name, census: census)
        }
    }

    private func acquireOwnershipLock(named name: String) throws -> VirtualMIDIEndpointOwnershipLock {
        switch runtime.acquireOwnershipLock() {
        case .acquired(let lock):
            return lock
        case .held:
            Log.warn(
                "Virtual MIDI port '\(name)' ownership lock is held by another process; skipping creation",
                subsystem: "midi"
            )
            throw MIDIPortError.ownershipLockHeld(name: name)
        case .unavailable(let reason):
            Log.warn(
                "Virtual MIDI port '\(name)' ownership lock is unavailable; skipping creation (\(reason))",
                subsystem: "midi"
            )
            throw MIDIPortError.ownershipLockUnavailable(name: name, reason: reason)
        }
    }

    @discardableResult
    private func disposeOwnedEndpoint(_ endpoint: MIDIEndpointRef) -> Bool {
        let status = runtime.disposeEndpoint(endpoint)
        guard status == noErr else {
            Log.warn(
                "Could not dispose virtual MIDI endpoint \(endpoint) (\(status)); retaining process ownership",
                subsystem: "midi"
            )
            return false
        }
        runtime.endpointRuntime.releaseProcessOwnership(of: endpoint)
        return true
    }

    private func assignStableUniqueID(
        to endpoint: MIDIEndpointRef,
        name: String,
        kind: VirtualMIDIEndpointKind
    ) throws {
        let uniqueID = VirtualMIDIEndpointIdentity.uniqueID(forPortNamed: name, kind: kind)
        let status = runtime.endpointRuntime.setUniqueID(endpoint, uniqueID)
        guard status == noErr else {
            if status == kMIDIIDNotUnique {
                Log.warn(
                    "Stable unique ID \(uniqueID) for virtual MIDI \(kind.rawValue) '\(name)' is already held by another endpoint",
                    subsystem: "midi"
                )
                throw MIDIPortError.uniqueIDCollision(name: name, kind: kind, uniqueID: uniqueID)
            }
            Log.warn(
                "Could not assign stable unique ID \(uniqueID) to virtual MIDI \(kind.rawValue) '\(name)': \(status)",
                subsystem: "midi"
            )
            throw MIDIPortError.uniqueIDAssignmentFailed(name: name, kind: kind, status: status)
        }
    }
}

enum MIDIPortError: Error, CustomStringConvertible {
    case clientCreationFailed(OSStatus)
    case notRunning
    case sourceCreationFailed(String, OSStatus)
    case destinationCreationFailed(String, OSStatus)
    case modeConflict(name: String, existing: MIDIPortMode, requested: MIDIPortMode)
    case foreignEndpointConflict(name: String, census: VirtualMIDIEndpointCensus)
    case censusUnknown(name: String, census: VirtualMIDIEndpointCensus)
    case ownershipLockHeld(name: String)
    case ownershipLockUnavailable(name: String, reason: String)
    case uniqueIDCollision(name: String, kind: VirtualMIDIEndpointKind, uniqueID: Int32)
    case uniqueIDAssignmentFailed(name: String, kind: VirtualMIDIEndpointKind, status: OSStatus)

    var heldElsewhere: Bool {
        switch self {
        case .ownershipLockHeld, .foreignEndpointConflict: true
        default: false
        }
    }

    var description: String {
        switch self {
        case .clientCreationFailed(let status):
            return "MIDI client creation failed (\(status))"
        case .notRunning:
            return "MIDI port manager is not running"
        case .sourceCreationFailed(let name, let status):
            return "MIDI source '\(name)' creation failed (\(status))"
        case .destinationCreationFailed(let name, let status):
            return "MIDI destination '\(name)' creation failed (\(status))"
        case .modeConflict(let name, let existing, let requested):
            return "MIDI port '\(name)' already exists as \(existing.rawValue), not \(requested.rawValue)"
        case .foreignEndpointConflict(let name, let census):
            return "MIDI port '\(name)' ownership conflict: \(census.endpointCount ?? 0) matching endpoint(s) are held by another process or left by a stale endpoint"
        case .censusUnknown(let name, let census):
            return "MIDI port '\(name)' was not created because its CoreMIDI endpoint census is unknown: \(census.reason ?? "no reason supplied")"
        case .ownershipLockHeld(let name):
            return "MIDI port '\(name)' was not created because \(VirtualMIDIEndpointOwnershipLock.heldHint)"
        case .ownershipLockUnavailable(let name, let reason):
            return "MIDI port '\(name)' was not created because cross-process ownership locking is unavailable: \(reason)"
        case .uniqueIDCollision(let name, let kind, let uniqueID):
            return "MIDI \(kind.rawValue) '\(name)' cannot claim stable unique ID \(uniqueID): another endpoint already holds it"
        case .uniqueIDAssignmentFailed(let name, let kind, let status):
            return "MIDI \(kind.rawValue) '\(name)' could not claim its stable unique ID (\(status))"
        }
    }
}
