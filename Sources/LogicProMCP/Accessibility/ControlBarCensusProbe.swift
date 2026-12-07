@preconcurrency import ApplicationServices
import Foundation

/// #1565: `LogicProMCP --probe-control-bar-census`. Runs the Control Bar census passes the server
/// runs, once each, read-only, and reports where each one stopped: the attribute, the AX status or
/// malformed shape, the element's role/subrole, its depth and its child-index path from the window.
/// It reuses the census readers themselves, so it makes the same reads and no others, plus one
/// re-read of the failing element's role/children slots to report their raw types. The
/// `batched_whole_window` pass is the census as released in 3.20.2 (no leaf or terminal roles).
enum ControlBarCensusProbe {
    private final class Tracker {
        var parents: [(child: AXUIElement, parent: AXUIElement, index: Int)] = []
        var roles: [(element: AXUIElement, role: String?)] = []
        var last: AXUIElement?
        var steps = 0
        var truncated: String?
        var aborts: [AXHelpers.CensusAbort] = []
        var nodes = AXHelpers.ElementIdentitySet()

        /// #1677 review: the edge the walk took, not the first listing. A child's parent is the
        /// latest listing of it before the walk entered it; once entered, it stays fixed.
        func observeChildren(_ parent: AXUIElement, _ children: [AXUIElement]) {
            for (index, child) in children.enumerated() where !nodes.contains(child) {
                parents.removeAll { CFEqual($0.child, child) }
                parents.append((child, parent, index))
            }
        }

        func observeRole(_ element: AXUIElement, _ role: String?) {
            last = element
            nodes.insert(element)
            roles.append((element, role))
        }

        func path(to element: AXUIElement, root: AXUIElement) -> String {
            var parts: [String] = []
            var current = element
            var guardCount = 0
            while !CFEqual(current, root), guardCount < 64,
                  let link = parents.first(where: { CFEqual($0.child, current) }) {
                let role = roles.last(where: { CFEqual($0.element, current) })?.role ?? "?"
                parts.append("\(role)[\(link.index)]")
                current = link.parent
                guardCount += 1
            }
            return (["AXWindow"] + parts.reversed()).joined(separator: "/")
        }
    }

    private static func describe(_ reading: Result<AnyObject?, AXHelpers.AXStatusError>) -> String {
        switch reading {
        case .failure(let error): return "status:\(error.diagnosticLabel)"
        case .success(.none): return "absent"
        case .success(.some(let value)):
            let type = CFCopyTypeIDDescription(CFGetTypeID(value)) as String
            if CFGetTypeID(value) == CFArrayGetTypeID() {
                return "\(type)[\(CFArrayGetCount(unsafeDowncast(value, to: CFArray.self)))]"
            }
            if let text = value as? String { return "\(type):\(text)" }
            return type
        }
    }

    private static func pass(
        _ name: String, window: AXUIElement, runtime: AXHelpers.Runtime,
        run: (Tracker) -> Result<AXHelpers.Census, AXHelpers.AXStatusError>
    ) -> [String: Any] {
        let tracker = Tracker()
        let started = DispatchTime.now().uptimeNanoseconds
        let result = run(tracker)
        var row: [String: Any] = [
            "pass": name,
            "steps": tracker.steps,
            "distinct_elements_with_role_read": tracker.nodes.count,
            "role_reads": tracker.roles.count,
            "duration_ms": ReadTimeline.ms(from: started, to: DispatchTime.now().uptimeNanoseconds),
        ]
        switch result {
        case .success(let census):
            row["completed"] = true
            row["candidates"] = census.candidates
        case .failure(let error):
            row["completed"] = false
            row["error"] = error.diagnosticLabel
        }
        row["aborts"] = tracker.aborts.map { abort -> [String: Any] in
            [
                "attribute": abort.attribute, "error": abort.error,
                "role": abort.role.map { $0 as Any } ?? NSNull(),
                "subrole": abort.subrole.map { $0 as Any } ?? NSNull(),
                "depth": abort.depth,
            ]
        }
        // #1565 review: the element the pass reports it stopped on, not the last one observed;
        // a budget or depth stop happens before the stopping element's role is observed.
        if let truncated = tracker.truncated { row["truncated"] = truncated }
        if case .failure = result, let element = tracker.aborts.first?.element ?? tracker.last {
            // #1677 review (CB-03): the path is the walk's own trail at the abort, not a
            // reconstruction from which parent listed an element first.
            if let abort = tracker.aborts.first, !abort.trail.isEmpty {
                func path(_ steps: ArraySlice<(element: AXUIElement, index: Int)>) -> String {
                    (["AXWindow"] + steps.map { step in
                        let role = tracker.roles.last(where: { CFEqual($0.element, step.element) })?.role ?? "?"
                        return "\(role)[\(step.index)]"
                    }).joined(separator: "/")
                }
                row["last_element_path"] = path(abort.trail[...])
                row["stopped_edge"] = ["parent_path": path(abort.trail.dropLast()),
                                       "child_index": abort.trail[abort.trail.count - 1].index]
            } else {
                row["last_element_path"] = tracker.path(to: element, root: window)
            }
            let slots = AXHelpers.getNonHelpAttributes(
                element, [kAXRoleAttribute as String, kAXChildrenAttribute as String], runtime: runtime)
            row["last_element_batched_slots"] = [
                "AXRole": describe(slots[0]), "AXChildren": describe(slots[1]),
            ]
            let scalarRole: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                element, kAXRoleAttribute as String, runtime: runtime)
            let scalarChildren = AXHelpers.childrenResult(element, runtime: runtime)
            row["last_element_scalar_reads"] = [
                "AXRole": describe(scalarRole),
                "AXChildren": {
                    switch scalarChildren {
                    case .success(let children): return "CFArray[\(children.count)]"
                    case .failure(let error): return "status:\(error.diagnosticLabel)"
                    }
                }(),
            ]
        }
        return row
    }

    /// The release comparison's work budget: permission checks and wall time. Past either it stops
    /// and is reported as `truncated`, so it cannot keep the probe from returning (#1677 review).
    static let comparisonStepBudget = 200_000
    static let comparisonDeadlineNs: UInt64 = 10_000_000_000

    /// The probe report for `window`. Read-only: the runtime is only read through. The current
    /// census passes run first; the 3.20.2 comparison runs last, under its work budget.
    static func report(
        window: AXUIElement, runtime: AXHelpers.Runtime,
        comparisonStepBudget: Int = comparisonStepBudget,
        comparisonDeadlineNs: UInt64 = comparisonDeadlineNs
    ) -> [String: Any] {
        var passes: [[String: Any]] = []
        func batched(pruned: Bool, _ tracker: Tracker, permitting: () -> Bool)
            -> Result<AXHelpers.Census, AXHelpers.AXStatusError> {
            AXHelpers.censusDescendantResult(
                of: window, role: kAXGroupRole, maxDepth: 32, runtime: runtime,
                requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                // The release comparison repeats a repeated handle, as 3.20.2's loop did.
                deduplicatingElements: pruned,
                alsoMatching: pruned ? AXLogicProElements.controlBarCandidateRoles : [],
                terminalRoles: pruned ? [kAXButtonRole as String] : [],
                leafRoles: pruned ? AXLogicProElements.controlBarCensusLeafRoles : [],
                readingAbortDetail: true,
                permittingRead: permitting,
                observingRole: tracker.observeRole,
                observingChildren: tracker.observeChildren,
                observingAbort: { tracker.aborts.append($0) })
        }
        if runtime.attributeValuesResult != nil {
            passes.append(pass("batched", window: window, runtime: runtime) { tracker in
                batched(pruned: true, tracker, permitting: { tracker.steps += 1; return true })
            })
        }
        passes.append(pass("scalar", window: window, runtime: runtime) { tracker in
            AXLogicProElements.completeControlBarCensus(
                of: window, matching: AXLogicProElements.controlBarCandidateRoles,
                terminalRoles: [kAXButtonRole as String], maxDepth: 32, runtime: runtime,
                leafRoles: AXLogicProElements.controlBarCensusLeafRoles,
                maxUniqueNodes: AXLogicProElements.controlBarCensusUniqueNodeBudget, readingAbortDetail: true,
                permittingRead: { tracker.steps += 1; return true },
                observingRole: tracker.observeRole,
                observingChildren: tracker.observeChildren,
                observingAbort: { tracker.aborts.append($0) })
        })
        if runtime.attributeValuesResult != nil {
            let deadline = DispatchTime.now().uptimeNanoseconds + comparisonDeadlineNs
            passes.append(pass("batched_whole_window", window: window, runtime: runtime) { tracker in
                batched(pruned: false, tracker, permitting: {
                    tracker.steps += 1
                    if tracker.steps > comparisonStepBudget { tracker.truncated = "step_budget"; return false }
                    if DispatchTime.now().uptimeNanoseconds > deadline { tracker.truncated = "deadline"; return false }
                    return true
                })
            })
        }
        return ["ok": true, "passes": passes]
    }
}
