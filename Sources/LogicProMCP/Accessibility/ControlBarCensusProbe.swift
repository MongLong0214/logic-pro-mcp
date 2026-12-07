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
        if case .failure = result, let element = tracker.aborts.first?.element ?? tracker.last {
            row["last_element_path"] = tracker.path(to: element, root: window)
            if let abort = tracker.aborts.first, let parent = abort.parent, let index = abort.childIndex {
                row["stopped_edge"] = ["parent_path": tracker.path(to: parent, root: window), "child_index": index]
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

    /// The probe report for `window`. Read-only: the runtime is only read through.
    static func report(window: AXUIElement, runtime: AXHelpers.Runtime) -> [String: Any] {
        var passes: [[String: Any]] = []
        if runtime.attributeValuesResult != nil {
            for pruned in [false, true] {
                passes.append(pass(pruned ? "batched" : "batched_whole_window",
                                   window: window, runtime: runtime) { tracker in
                    AXHelpers.censusDescendantResult(
                        of: window, role: kAXGroupRole, maxDepth: 32, runtime: runtime,
                        requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                        // The release comparison repeats a repeated handle, as 3.20.2's loop did.
                        deduplicatingElements: pruned,
                        alsoMatching: pruned ? AXLogicProElements.controlBarCandidateRoles : [],
                        terminalRoles: pruned ? [kAXButtonRole as String] : [],
                        leafRoles: pruned ? AXLogicProElements.controlBarCensusLeafRoles : [],
                        readingAbortDetail: true,
                        permittingRead: { tracker.steps += 1; return true },
                        observingRole: tracker.observeRole,
                        observingChildren: tracker.observeChildren,
                        observingAbort: { tracker.aborts.append($0) })
                })
            }
        }
        passes.append(pass("scalar", window: window, runtime: runtime) { tracker in
            AXLogicProElements.completeControlBarCensus(
                of: window, matching: [kAXGroupRole as String, kAXToolbarRole as String],
                terminalRoles: [kAXButtonRole as String], maxDepth: 32, runtime: runtime,
                leafRoles: AXLogicProElements.controlBarCensusLeafRoles,
                maxUniqueNodes: AXLogicProElements.controlBarCensusUniqueNodeBudget, readingAbortDetail: true,
                permittingRead: { tracker.steps += 1; return true },
                observingRole: tracker.observeRole,
                observingChildren: tracker.observeChildren,
                observingAbort: { tracker.aborts.append($0) })
        })
        return ["ok": true, "passes": passes]
    }
}
