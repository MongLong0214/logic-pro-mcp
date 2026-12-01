import Foundation

/// #1565: where one resource read spends its time, phase by phase.
///
/// A read that times out used to say only that 25 seconds passed. With this, the reply (and one
/// stderr line) names each phase the read reached and when, so a slow or timed-out
/// `logic://transport/state` says whether it waited for `AccessibilityChannel`, resolved Logic's
/// window, located the control bar, or read its checkboxes, and what held the channel meanwhile.
///
/// Cost: one lock and one array append per phase, a handful per read. The recorder is a task
/// local, so code outside a timed read pays one task-local lookup per mark and records nothing.
final class ReadTimeline: @unchecked Sendable {
    @TaskLocal static var current: ReadTimeline?

    /// A read that loops is still bounded: events past this many are counted, not stored.
    static let maxEvents = 64

    private let lock = NSLock()
    private let startNs: UInt64
    private var events: [(name: String, atNs: UInt64)] = []
    private var dropped = 0
    private var waitedBehind: AXActorOccupancy.Holding?
    private var waitedOn: AXActorOccupancy?
    /// Per walk: its read-permission checks (`steps`), and the longest gap between two of them.
    /// A census asks permission before each AX request and again for children it already holds
    /// from a batched read, so `steps` is at least the number of AX requests, not equal to it; the
    /// longest gap bounds the slowest single request.
    private var walks: [String: (steps: Int, lastNs: UInt64, maxGapNs: UInt64)] = [:]

    init(startNs: UInt64 = ReadTimeline.nowNs()) { self.startNs = startNs }

    static func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Record that the current read reached `phase`. No-op outside a timed read.
    static func mark(_ phase: String) { current?.record(phase) }

    func record(_ phase: String, atNs: UInt64 = ReadTimeline.nowNs()) {
        lock.withLock {
            if events.count < Self.maxEvents { events.append((phase, atNs)) } else { dropped += 1 }
        }
    }

    /// Count one step of the walk `name` (the census calls this from its read-permission check).
    static func tick(_ name: String) { current?.countStep(name) }

    func countStep(_ name: String, atNs: UInt64 = ReadTimeline.nowNs()) {
        lock.withLock {
            if var walk = walks[name] {
                walk.maxGapNs = max(walk.maxGapNs, atNs &- walk.lastNs)
                walk.steps += 1
                walk.lastNs = atNs
                walks[name] = walk
            } else {
                walks[name] = (1, atNs, 0)
            }
        }
    }

    /// The first holder of `AccessibilityChannel` this read found when it asked for the channel,
    /// and the channel's occupancy record, which the snapshot reads for the current holder.
    func noteWaiting(behind holder: AXActorOccupancy.Holding?, on occupancy: AXActorOccupancy? = nil) {
        lock.withLock {
            if waitedBehind == nil { waitedBehind = holder }
            if waitedOn == nil { waitedOn = occupancy }
        }
    }

    private static func ms(_ ns: UInt64) -> Double { (Double(ns) / 1_000_000 * 10).rounded() / 10 }

    /// Wire form: `{elapsed_ms, phases: [[name, ms since the read began], ...], last_phase,
    /// ax_actor_holder_at_wait?, ax_actor_holder_now?, ax_actor_recent}`.
    func snapshot(nowNs: UInt64 = ReadTimeline.nowNs()) -> [String: Any] {
        let (events, dropped, waitedBehind, walks, occupancy) = lock.withLock {
            (self.events, self.dropped, self.waitedBehind, self.walks, self.waitedOn)
        }
        var out: [String: Any] = [
            "elapsed_ms": Self.ms(nowNs &- startNs),
            "phases": events.map { [$0.name, Self.ms($0.atNs &- startNs)] as [Any] },
            "last_phase": events.last?.name ?? NSNull(),
        ]
        if dropped > 0 { out["phases_dropped"] = dropped }
        if !walks.isEmpty {
            out["ax_walks"] = walks.mapValues { ["steps": $0.steps, "max_gap_ms": Self.ms($0.maxGapNs)] as [String: Any] }
        }
        if let waitedBehind { out["ax_actor_holder_at_wait"] = waitedBehind.fields(nowNs: nowNs, originNs: startNs) }
        if let now = occupancy?.current() { out["ax_actor_holder_now"] = now.fields(nowNs: nowNs, originNs: startNs) }
        let recent = occupancy?.recent(endedAfterNs: startNs) ?? []
        if !recent.isEmpty {
            out["ax_actor_recent"] = recent.map { $0.fields(nowNs: nowNs, originNs: startNs) }
        }
        return out
    }

    /// #1565: what a timed-out read's own timeline says its time went to, as the first likely cause,
    /// or nil when the timeline shows nothing past the start of the work (then nothing is measured).
    /// A read still waiting for `AccessibilityChannel` names the operation holding it and for how
    /// long; otherwise the read names the phase it was in and how long it had run.
    static func measuredCause(_ timing: [String: Any]) -> String? {
        guard let last = (timing["phases"] as? [[Any]])?.last, last.count == 2,
              let phase = last[0] as? String, let at = last[1] as? Double,
              !["read_start", "work_started"].contains(phase),
              let elapsed = timing["elapsed_ms"] as? Double else { return nil }
        if phase.hasPrefix("ax_actor_wait:"),
           let holder = (timing["ax_actor_holder_now"] ?? timing["ax_actor_holder_at_wait"]) as? [String: Any],
           let operation = holder["operation"] as? String,
           let held = holder["held_ms"] as? Double {
            let owner = holder["owner"] as? String == "poller" ? "the background poller's" : "another request's"
            return "Measured: the read was waiting for the Accessibility channel, held by \(owner) "
                + "\(operation) for \(Int(held.rounded())) ms"
        }
        return "Measured: the read was in phase \(phase) for \(Int((elapsed - at).rounded())) ms when the deadline fired"
    }

    /// One stderr line for a read; the reporter can capture it without reading the body.
    func logLine(uri: String, outcome: String) -> String {
        let snap = snapshot()
        let phases = (snap["phases"] as? [[Any]] ?? []).map { "\($0[0])@\($0[1])" }.joined(separator: " ")
        var line = "read_timing uri=\(uri) outcome=\(outcome) elapsed_ms=\(snap["elapsed_ms"] ?? "?") phases=[\(phases)]"
        for (name, walk) in (snap["ax_walks"] as? [String: [String: Any]] ?? [:]).sorted(by: { $0.key < $1.key }) {
            line += " walk=\(name):steps=\(walk["steps"] ?? "?"),max_gap_ms=\(walk["max_gap_ms"] ?? "?")"
        }
        if let held = snap["ax_actor_holder_at_wait"] as? [String: Any] {
            line += " waited_behind=\(held["owner"] ?? "?"):\(held["operation"] ?? "?")"
        }
        return line
    }
}

/// #1565: what is holding `AccessibilityChannel`'s actor, and what held it recently.
///
/// Every AX operation runs synchronously inside that actor, so a read that waits for it waits for
/// whatever operation is inside: another client request, or the background poller's track, mixer
/// or marker read. This records each holder (operation, owner, start) so a read can say what it
/// waited behind.
final class AXActorOccupancy: @unchecked Sendable {
    /// Who asked: the background poller marks its own work; everything else is a request.
    @TaskLocal static var owner: String = "request"

    struct Holding: Sendable {
        let operation: String
        let owner: String
        let startNs: UInt64
        var endNs: UInt64?

        init(operation: String, owner: String, startNs: UInt64, endNs: UInt64? = nil) {
            self.operation = operation
            self.owner = owner
            self.startNs = startNs
            self.endNs = endNs
        }

        func fields(nowNs: UInt64, originNs: UInt64) -> [String: Any] {
            let end = endNs ?? nowNs
            var out: [String: Any] = [
                "operation": operation,
                "owner": owner,
                "held_ms": (Double(end &- startNs) / 1_000_000 * 10).rounded() / 10,
                // Relative to the read's own start; negative when it began before the read.
                "started_at_ms": ((Double(startNs) - Double(originNs)) / 1_000_000 * 10).rounded() / 10,
            ]
            if endNs == nil { out["in_progress"] = true }
            return out
        }
    }

    /// Holdings longer than this are logged at info when they end.
    static let logAboveNs: UInt64 = 2_000_000_000
    static let recentCapacity = 24

    private let lock = NSLock()
    private var stack: [(token: UInt64, holding: Holding)] = []
    private var finished: [Holding] = []
    private var nextToken: UInt64 = 0

    init() {}

    /// Call on entry to the actor. The returned token ends this holding.
    func enter(_ operation: String, nowNs: UInt64 = ReadTimeline.nowNs()) -> UInt64 {
        let holding = Holding(operation: operation, owner: Self.owner, startNs: nowNs)
        return lock.withLock {
            nextToken &+= 1
            stack.append((nextToken, holding))
            return nextToken
        }
    }

    func exit(_ token: UInt64, nowNs: UInt64 = ReadTimeline.nowNs()) {
        let ended: Holding? = lock.withLock {
            guard let index = stack.lastIndex(where: { $0.token == token }) else { return nil }
            var holding = stack.remove(at: index).holding
            holding.endNs = nowNs
            finished.append(holding)
            if finished.count > Self.recentCapacity { finished.removeFirst(finished.count - Self.recentCapacity) }
            return holding
        }
        if let ended, let end = ended.endNs, end &- ended.startNs > Self.logAboveNs {
            let ms = Int((end &- ended.startNs) / 1_000_000)
            Log.info("ax_actor_held ms=\(ms) owner=\(ended.owner) operation=\(ended.operation)", subsystem: "ax")
        }
    }

    /// The innermost current holder, if any.
    func current() -> Holding? { lock.withLock { stack.last?.holding } }

    /// Finished holdings that ended after `endedAfterNs`, oldest first.
    func recent(endedAfterNs: UInt64) -> [Holding] {
        lock.withLock { finished.filter { ($0.endNs ?? 0) > endedAfterNs } }
    }
}
