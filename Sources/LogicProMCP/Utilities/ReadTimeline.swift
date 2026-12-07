import Foundation

/// #1565: where one resource read spends its time, phase by phase.
///
/// A read that times out used to say only that 25 seconds passed. With this, the reply (and one
/// stderr line) names each phase the read reached and when, so a slow or timed-out
/// `logic://transport/state` says whether it waited for `AccessibilityChannel`, resolved Logic's
/// window, located the control bar, or read its checkboxes, and what ran on the channel meanwhile.
///
/// Every timestamp is taken inside the lock that stores it, and a snapshot takes its cutoff inside
/// the timeline's lock before it reads `AXActorOccupancy`. So a snapshot is one view as of its
/// cutoff: everything recorded at or before the cutoff is in it, and anything after is not.
///
/// Cost: one lock and one append per phase, a handful per read, plus one counter increment per
/// census step. The recorder is a task local, so code outside a timed read pays one task-local
/// lookup per mark and records nothing.
final class ReadTimeline: @unchecked Sendable {
    @TaskLocal static var current: ReadTimeline?

    /// A read that loops is still bounded: events past this many are counted, not stored.
    static let maxEvents = 64
    static let maxWaits = 16
    static let maxWalks = 16

    /// One request for `AccessibilityChannel` made by this read.
    struct Wait {
        let id: Int
        let operation: String
        let startNs: UInt64
        var acquiredNs: UInt64?
    }

    /// One census pass: its read-permission checks (`steps`) and the longest gap inside the pass.
    /// A census asks permission before each AX request and again for children it already holds
    /// from a batched read, so `steps` is at least the number of AX requests, not equal to it.
    /// Gaps are measured only inside a pass (begin, steps, end), never across two passes.
    struct Walk {
        let name: String
        let startNs: UInt64
        var endNs: UInt64?
        var completed: Bool?
        var steps = 0
        var lastNs: UInt64
        var maxGapNs: UInt64 = 0
        /// #1565: why the pass stopped, with the step count at that moment. First one wins.
        var abort: (cause: AXHelpers.CensusAbort, step: Int, atNs: UInt64)?
    }

    private let lock = NSLock()
    private let startNs: UInt64
    private var events: [(name: String, atNs: UInt64)] = []
    private var dropped = 0
    private var waits: [Wait] = []
    private var walks: [Walk] = []
    private var openWalk: Int?
    private var occupancy: AXActorOccupancy?
    private var published: [String: Any]?

    init(startNs: UInt64 = ReadTimeline.nowNs()) { self.startNs = startNs }

    static func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Duration in ms, one decimal, never negative.
    static func ms(from start: UInt64, to end: UInt64) -> Double {
        guard end > start else { return 0 }
        return (Double(end - start) / 1_000_000 * 10).rounded() / 10
    }

    /// Signed offset in ms of `at` from `origin`, one decimal (negative before the origin).
    static func offsetMs(_ at: UInt64, from origin: UInt64) -> Double {
        at >= origin ? ms(from: origin, to: at) : -ms(from: at, to: origin)
    }

    // MARK: - Recording

    /// Record that the current read reached `phase`. No-op outside a timed read.
    static func mark(_ phase: String) { current?.record(phase) }

    /// `atNs` is for tests; live callers let the timestamp be taken inside the lock.
    func record(_ phase: String, atNs: UInt64? = nil) {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            if events.count < Self.maxEvents { events.append((phase, at)) } else { dropped += 1 }
        }
    }

    /// This read asks `occupancy`'s actor for `operation`. Returns the wait's identity, which the
    /// actor-side entry passes to `acquired`. Also records the `ax_actor_wait:` phase.
    func beginWait(_ operation: String, on occupancy: AXActorOccupancy, atNs: UInt64? = nil) -> Int? {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            if self.occupancy == nil { self.occupancy = occupancy }
            if events.count < Self.maxEvents { events.append(("ax_actor_wait:\(operation)", at)) } else { dropped += 1 }
            guard waits.count < Self.maxWaits else { return nil }
            let id = waits.count
            waits.append(Wait(id: id, operation: operation, startNs: at))
            return id
        }
    }

    /// The actor began running this read's request `id`.
    func acquired(_ id: Int?, atNs: UInt64? = nil) {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            guard let id, waits.indices.contains(id) else { return }
            waits[id].acquiredNs = at
            if events.count < Self.maxEvents {
                events.append(("ax_actor_acquired:\(waits[id].operation)", at))
            } else { dropped += 1 }
        }
    }

    /// Start one census pass named `name`. Steps counted by `tick` go to the open pass.
    static func beginWalk(_ name: String) -> Int? { current?.beginWalk(name) }
    static func endWalk(_ id: Int?, completed: Bool) { current?.endWalk(id, completed: completed) }
    /// Record why the open census pass is about to fail. No-op outside a timed read.
    static func noteAbort(_ abort: AXHelpers.CensusAbort) { current?.noteAbort(abort) }

    func noteAbort(_ abort: AXHelpers.CensusAbort, atNs: UInt64? = nil) {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            guard let index = openWalk, walks[index].abort == nil else { return }
            walks[index].abort = (abort, walks[index].steps, at)
        }
    }

    /// Count one step of the open census pass (the census calls this from its permission check).
    static func tick() { current?.countStep() }

    func beginWalk(_ name: String, atNs: UInt64? = nil) -> Int? {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            guard walks.count < Self.maxWalks else { return nil }
            let operation = waits.last(where: { $0.acquiredNs != nil })?.operation
            walks.append(Walk(name: operation.map { "\($0):\(name)" } ?? name, startNs: at, lastNs: at))
            openWalk = walks.count - 1
            return openWalk
        }
    }

    func countStep(atNs: UInt64? = nil) {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            guard let index = openWalk else { return }
            walks[index].maxGapNs = max(walks[index].maxGapNs, at > walks[index].lastNs ? at - walks[index].lastNs : 0)
            walks[index].steps += 1
            walks[index].lastNs = at
        }
    }

    func endWalk(_ id: Int?, completed: Bool, atNs: UInt64? = nil) {
        lock.withLock {
            let at = atNs ?? Self.nowNs()
            guard let id, walks.indices.contains(id), walks[id].endNs == nil else { return }
            walks[id].maxGapNs = max(walks[id].maxGapNs, at > walks[id].lastNs ? at - walks[id].lastNs : 0)
            walks[id].endNs = at
            walks[id].completed = completed
            if openWalk == id { openWalk = nil }
        }
    }

    // MARK: - Snapshot

    /// Wire form, as of one cutoff:
    /// `{elapsed_ms, phases: [[name, ms]], last_phase, ax_waits: [...], ax_walks: [...]}`.
    /// `ax_waits` lists each request this read made for `AccessibilityChannel`, how long it waited,
    /// whether it got the channel by the cutoff, and the operations that RAN on the channel during
    /// that wait (`blockers`, by overlap; see `AXActorOccupancy.running`).
    func snapshot(cutoffNs: UInt64? = nil) -> [String: Any] {
        // One capture: the cutoff, this read's events and the channel's holdings are copied while
        // both locks are held (timeline, then occupancy; occupancy never takes the timeline's lock),
        // so nothing recorded or evicted after the cutoff can change this snapshot.
        let (cutoff, events, dropped, waits, walks, holds) = lock.withLock {
            let captured = occupancy?.capture(cutoffNs: cutoffNs)
                ?? (cutoff: cutoffNs ?? Self.nowNs(), holds: [AXActorOccupancy.Holding]())
            return (captured.cutoff, self.events, self.dropped, self.waits, self.walks, captured.holds)
        }
        let seen = events.filter { $0.atNs <= cutoff }
        var out: [String: Any] = [
            "elapsed_ms": Self.ms(from: startNs, to: cutoff),
            "phases": seen.map { [$0.name, Self.offsetMs($0.atNs, from: startNs)] as [Any] },
            "last_phase": seen.last?.name ?? NSNull(),
        ]
        if dropped > 0 { out["phases_dropped"] = dropped }
        let waitRows: [[String: Any]] = waits.filter { $0.startNs <= cutoff }.map { wait in
            let acquired = wait.acquiredNs.flatMap { $0 <= cutoff ? $0 : nil }
            let end = acquired ?? cutoff
            var row: [String: Any] = [
                "operation": wait.operation,
                "started_at_ms": Self.offsetMs(wait.startNs, from: startNs),
                "waited_ms": Self.ms(from: wait.startNs, to: end),
                "acquired": acquired != nil,
            ]
            let shares = AXActorOccupancy.running(in: holds, from: wait.startNs, to: end, cutoffNs: cutoff)
            row["blockers"] = shares.map { $0.fields(cutoffNs: cutoff, originNs: startNs) }
            let credited = shares.reduce(UInt64(0)) { $0 + $1.overlapNs }
            let span = end > wait.startNs ? end - wait.startNs : 0
            row["unattributed_ms"] = Self.ms(from: 0, to: span > credited ? span - credited : 0)
            let suspended = AXActorOccupancy.suspended(in: holds, from: wait.startNs, to: end, cutoffNs: cutoff)
            if !suspended.isEmpty {
                row["suspended"] = suspended.map { ["operation": $0.operation, "owner": $0.owner] }
            }
            return row
        }
        if !waitRows.isEmpty { out["ax_waits"] = waitRows }
        let walkRows: [[String: Any]] = walks.filter { $0.startNs <= cutoff }.map { walk in
            let ended = walk.endNs.flatMap { $0 <= cutoff ? $0 : nil }
            var row: [String: Any] = [
                "name": walk.name,
                "steps": walk.steps,
                "duration_ms": Self.ms(from: walk.startNs, to: ended ?? cutoff),
                "max_gap_ms": Self.ms(from: 0, to: walk.maxGapNs),
                "completed": ended == nil ? NSNull() : (walk.completed ?? false) as Any,
            ]
            // An abort after the cutoff is not part of a snapshot taken at the cutoff.
            if let abort = walk.abort, abort.atNs <= cutoff {
                row["abort"] = [
                    "attribute": abort.cause.attribute,
                    "error": abort.cause.error,
                    "role": abort.cause.role.map { $0 as Any } ?? NSNull(),
                    "subrole": abort.cause.subrole.map { $0 as Any } ?? NSNull(),
                    "depth": abort.cause.depth,
                    "step": abort.step,
                ] as [String: Any]
            }
            return row
        }
        if !walkRows.isEmpty { out["ax_walks"] = walkRows }
        return out
    }

    /// The snapshot a reply carried, so the stderr line reports exactly what the client saw.
    func publish(_ snapshot: [String: Any]) { lock.withLock { published = snapshot } }
    var publishedSnapshot: [String: Any]? { lock.withLock { published } }

    // MARK: - Interpretation

    /// #1565: what a timed-out read's own timeline says its time went to, as the first likely cause,
    /// or nil when the timeline shows nothing past the start of the work (then nothing is measured).
    /// A read still waiting for `AccessibilityChannel` names the operation that ran on the channel
    /// for the largest part of THAT wait, how long, and whether it had finished; otherwise the read
    /// names the phase it was in and how long it had run.
    static func measuredCause(_ timing: [String: Any]) -> String? {
        guard let last = (timing["phases"] as? [[Any]])?.last, last.count == 2,
              let phase = last[0] as? String, let at = last[1] as? Double,
              !["read_start", "work_started"].contains(phase),
              let elapsed = timing["elapsed_ms"] as? Double else { return nil }
        if phase.hasPrefix("ax_actor_wait:"),
           let wait = (timing["ax_waits"] as? [[String: Any]])?.last,
           wait["acquired"] as? Bool == false,
           let operation = wait["operation"] as? String,
           let waited = wait["waited_ms"] as? Double {
            let blockers = (wait["blockers"] as? [[String: Any]]) ?? []
            let unattributed = wait["unattributed_ms"] as? Double ?? 0
            let suspended = ((wait["suspended"] as? [[String: Any]]) ?? []).compactMap { $0["operation"] as? String }
            let suspendedNote = suspended.isEmpty ? "" : " (suspended inside it: \(suspended.joined(separator: ", ")))"
            guard let top = blockers.max(by: { ($0["overlap_ms"] as? Double ?? 0) < ($1["overlap_ms"] as? Double ?? 0) }),
                  let blocker = top["operation"] as? String,
                  let overlap = top["overlap_ms"] as? Double else {
                return "Measured: the read waited \(Int(waited.rounded())) ms for the Accessibility channel "
                    + "(\(operation)) and no operation was observed running on it during the wait\(suspendedNote)"
            }
            let state = top["completed"] as? Bool == true ? "then finished" : "still running at the deadline"
            var cause = "Measured: the read waited \(Int(waited.rounded())) ms for the Accessibility channel "
                + "(\(operation)); \(ownerPhrase(top["owner"] as? String)) \(blocker) ran on it for "
                + "\(Int(overlap.rounded())) ms of that wait, \(state)"
            if unattributed >= 1 {
                cause += "; \(Int(unattributed.rounded())) ms of the wait were not observed running any operation\(suspendedNote)"
            }
            return cause
        }
        return "Measured: the read was in phase \(phase) for \(Int((elapsed - at).rounded())) ms when the deadline fired"
    }

    static func ownerPhrase(_ owner: String?) -> String {
        switch owner {
        case AXActorOccupancy.backgroundPoller: return "the background poller's"
        case AXActorOccupancy.explicitRefresh: return "an explicit cache refresh's"
        default: return "another request's"
        }
    }

    /// The resource a URI names, without its query or fragment, for logs. A query can carry a
    /// caller's prompt or search text, which has no place in a default-level log.
    static func routeLabel(_ uri: String) -> String {
        guard let parts = URLComponents(string: uri), let scheme = parts.scheme else { return "unparsed-uri" }
        return "\(scheme)://\(parts.host ?? "")\(parts.path)"
    }

    /// One stderr line for a read, built from the same snapshot the reply carried.
    static func logLine(route: String, outcome: String, snapshot snap: [String: Any]) -> String {
        let phases = (snap["phases"] as? [[Any]] ?? []).map { "\($0[0])@\($0[1])" }.joined(separator: " ")
        var line = "read_timing route=\(route) outcome=\(outcome) elapsed_ms=\(snap["elapsed_ms"] ?? "?") phases=[\(phases)]"
        for walk in snap["ax_walks"] as? [[String: Any]] ?? [] {
            line += " walk=\(walk["name"] ?? "?"):steps=\(walk["steps"] ?? "?"),duration_ms=\(walk["duration_ms"] ?? "?"),max_gap_ms=\(walk["max_gap_ms"] ?? "?")"
            if let abort = walk["abort"] as? [String: Any] {
                line += ",abort=\(abort["attribute"] ?? "?"):\(abort["error"] ?? "?")@step\(abort["step"] ?? "?"),depth=\(abort["depth"] ?? "?"),role=\(abort["role"] ?? "?"),subrole=\(abort["subrole"] ?? "?")"
            }
        }
        for wait in snap["ax_waits"] as? [[String: Any]] ?? [] {
            let blockers = (wait["blockers"] as? [[String: Any]] ?? [])
                .map { "\($0["owner"] ?? "?"):\($0["operation"] ?? "?")/\($0["overlap_ms"] ?? "?")ms" }
                .joined(separator: ",")
            line += " wait=\(wait["operation"] ?? "?"):\(wait["waited_ms"] ?? "?")ms,acquired=\(wait["acquired"] ?? "?")"
            if !blockers.isEmpty { line += ",ran=[\(blockers)]" }
        }
        return line
    }
}

/// #1565: which operations ran on `AccessibilityChannel`'s actor, and when.
///
/// The actor runs one job at a time. An operation that awaits inside the actor (a suspended
/// operation) lets another job run; that job's entry while the first is still open is how this
/// tells the two apart: at any instant the operation running on the actor is the open holding that
/// entered last, and every earlier open holding is suspended. A holding that saw another entry
/// while open is reported `interleaved`. A wait is blamed only on the time each operation actually
/// ran during that wait.
final class AXActorOccupancy: @unchecked Sendable {
    /// Who asked. The background poller and an explicit cache refresh (a cycle a request asked for)
    /// mark their own work; everything else is a request.
    @TaskLocal static var owner: String = AXActorOccupancy.request

    static let request = "request"
    static let backgroundPoller = "poller"
    static let explicitRefresh = "refresh"

    struct Holding: Sendable {
        let id: UInt64
        let operation: String
        let owner: String
        let startNs: UInt64
        var endNs: UInt64?
        var interleaved = false
        /// When another operation first entered while this one was open: from then on this one is
        /// known to be suspended. Its resumption is not observable, so no later time is credited to it.
        var suspendedAtNs: UInt64?

        init(id: UInt64, operation: String, owner: String, startNs: UInt64, endNs: UInt64? = nil) {
            self.id = id
            self.operation = operation
            self.owner = owner
            self.startNs = startNs
            self.endNs = endNs
        }
    }

    /// One operation's share of a wait.
    struct Share {
        let holding: Holding
        let overlapNs: UInt64
        /// Another operation entered while this one was open, by the cutoff: it suspended.
        let interleaved: Bool

        func fields(cutoffNs: UInt64, originNs: UInt64) -> [String: Any] {
            let ended = holding.endNs.flatMap { $0 <= cutoffNs ? $0 : nil }
            return [
                "operation": holding.operation,
                "owner": holding.owner,
                "overlap_ms": ReadTimeline.ms(from: 0, to: overlapNs),
                "held_ms": ReadTimeline.ms(from: holding.startNs, to: ended ?? cutoffNs),
                "started_at_ms": ReadTimeline.offsetMs(holding.startNs, from: originNs),
                "completed": ended != nil,
                "interleaved": interleaved,
            ]
        }
    }

    /// Holdings longer than this are logged at info when they end.
    static let logAboveNs: UInt64 = 2_000_000_000
    /// Finished holdings are kept this long after they end (longer than any read's deadline), so a
    /// burst of completions cannot evict a holding a read still has to account for. Open ones are
    /// always kept; `finishedCapacity` only bounds memory.
    static let retentionNs: UInt64 = 120_000_000_000
    static let finishedCapacity = 4_096

    private let lock = NSLock()
    private var open: [Holding] = []
    private var finished: [Holding] = []
    private var nextID: UInt64 = 0

    init() {}

    /// Call on entry to the actor. The returned id ends this holding.
    func enter(_ operation: String, nowNs: UInt64? = nil) -> UInt64 {
        let owner = Self.owner
        return lock.withLock {
            let at = nowNs ?? ReadTimeline.nowNs()
            nextID &+= 1
            for index in open.indices {
                open[index].interleaved = true
                if open[index].suspendedAtNs == nil { open[index].suspendedAtNs = at }
            }
            open.append(Holding(id: nextID, operation: operation, owner: owner, startNs: at))
            return nextID
        }
    }

    func exit(_ id: UInt64, nowNs: UInt64? = nil) {
        let ended: Holding? = lock.withLock {
            guard let index = open.firstIndex(where: { $0.id == id }) else { return nil }
            var holding = open.remove(at: index)
            holding.endNs = nowNs ?? ReadTimeline.nowNs()
            finished.append(holding)
            let end = holding.endNs ?? 0
            if end > Self.retentionNs {
                finished.removeAll { ($0.endNs ?? 0) < end - Self.retentionNs }
            }
            if finished.count > Self.finishedCapacity { finished.removeFirst(finished.count - Self.finishedCapacity) }
            return holding
        }
        if let ended, let end = ended.endNs, end > ended.startNs, end - ended.startNs > Self.logAboveNs {
            Log.info("ax_actor_held ms=\((end - ended.startNs) / 1_000_000) owner=\(ended.owner) "
                + "operation=\(ended.operation) interleaved=\(ended.interleaved)", subsystem: "ax")
        }
    }

    /// Every retained holding that had started by `cutoffNs`, as recorded now. A holding whose end
    /// is after the cutoff is treated as open at the cutoff by the callers.
    func holds(startedAtOrBefore cutoffNs: UInt64) -> [Holding] {
        lock.withLock { (finished + open).filter { $0.startNs <= cutoffNs } }
    }

    /// The cutoff (now, unless given) and every retained holding, read under this lock in one step.
    func capture(cutoffNs: UInt64?) -> (cutoff: UInt64, holds: [Holding]) {
        lock.withLock {
            let cutoff = cutoffNs ?? ReadTimeline.nowNs()
            return (cutoff, (finished + open).filter { $0.startNs <= cutoff })
        }
    }

    /// When `h` stopped being known to run: its end, or the first entry of another operation while
    /// it was open, whichever came first, as of `cutoffNs`.
    private static func runEnd(_ h: Holding, cutoffNs: UInt64) -> UInt64 {
        var end = min(h.endNs ?? cutoffNs, cutoffNs)
        if let suspended = h.suspendedAtNs, suspended <= cutoffNs { end = min(end, suspended) }
        return end
    }

    /// Operations open but known suspended (they had been interrupted by another entry) for part of
    /// `from`..`to`: listed, never credited.
    static func suspended(in holds: [Holding], from: UInt64, to: UInt64, cutoffNs: UInt64) -> [Holding] {
        holds.filter { h in
            let open = min(h.endNs ?? cutoffNs, cutoffNs)
            let run = runEnd(h, cutoffNs: cutoffNs)
            return run < open && run < to && open > from
        }
    }

    /// How long each operation was observed RUNNING on the actor between `from` and `to`, largest
    /// first. An operation runs from its entry until it ends or another operation enters while it
    /// is open (then it is suspended); at each instant the latest-entered running one is credited.
    static func running(in holds: [Holding], from: UInt64, to: UInt64, cutoffNs: UInt64) -> [Share] {
        guard to > from else { return [] }
        func end(_ h: Holding) -> UInt64 { runEnd(h, cutoffNs: cutoffNs) }
        let relevant = holds.filter { $0.startNs < to && end($0) > from }
        guard !relevant.isEmpty else { return [] }
        var bounds = Set([from, to])
        for h in relevant {
            if h.startNs > from && h.startNs < to { bounds.insert(h.startNs) }
            let e = end(h)
            if e > from && e < to { bounds.insert(e) }
        }
        let points = bounds.sorted()
        var share: [UInt64: UInt64] = [:]
        for (a, b) in zip(points, points.dropFirst()) {
            let runningNow = relevant.filter { $0.startNs <= a && end($0) > a }.max { $0.startNs < $1.startNs }
            if let runningNow { share[runningNow.id, default: 0] += b - a }
        }
        return relevant.compactMap { h in
            share[h.id].map { overlap in
                let openEnd = min(h.endNs ?? cutoffNs, cutoffNs)
                let interleaved = holds.contains { $0.id != h.id && $0.startNs > h.startNs && $0.startNs < openEnd }
                return Share(holding: h, overlapNs: overlap, interleaved: interleaved)
            }
        }.sorted { $0.overlapNs > $1.overlapNs }
    }
}
