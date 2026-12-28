import CryptoKit
import Foundation
import MCP

struct CommittedNoteEdit: Sendable {
    let id = UUID().uuidString
    let edit: NoteEdit
    let digest: String

    #if FAULT_TEST_SEAM
    static func testing(_ edit: NoteEdit) -> IndependentExpectedProof { .transform(Self(edit)) }
    #endif

    fileprivate init(_ edit: NoteEdit) {
        self.edit = edit
        digest = midiRegionNoteDigest(edit.expected, ppq: edit.plan.beforeSnapshot.ppq)
    }
}

actor LiveNoteTransform {
    static let shared = LiveNoteTransform()
    private typealias Cell = EventListReadbackCollector.EditCell
    private struct Entry {
        weak var cache: StateCache?
        let project: StateCache.ProjectIdentity
        let edit: NoteEdit
        let request: NoteEdit.Request
        let cell: Cell
        var attempt: CommittedNoteEdit?
        var ownsEvent = false
        var inverseWitnessed = false
        var inverseView: EventListReadbackCollector.EditView?
        var mismatch: TransformVerdict?
        var inverse: CommittedNoteEdit?
        var phase = "preview"
    }
    private var entries: [String: Entry] = [:]
    private var busy = Set<String>()

    static func ownsChange(submitted: Bool, witnessed: Bool, sameRow: Bool) -> Bool {
        submitted && witnessed && sameRow
    }

    static func request(_ params: [String: Value]) -> NoteEdit.Request? {
        if params.count == 3 {
            if case let .int(value)? = params["velocity"] { return .velocity(value) }
            if case let .int(delta)? = params["semitones"] { return .transpose(delta) }
        }
        if params.count == 4, case let .int(percent)? = params["scale_percent"],
           case let .int(pivot)? = params["pivot"] { return .scale(percent: percent, pivot: pivot) }
        return nil
    }

    private func reply(_ phase: String, key: String? = nil, edit: NoteEdit? = nil,
                       mismatch: TransformVerdict? = nil, uiRestored: Bool? = nil,
                       attempted: Bool = false, verified: Bool = false, error: Bool = false) -> CallTool.Result {
        var body: [String: Any] = ["success": !error, "phase": phase, "state": verified ? "A" : "B", "verified": verified,
                                   "write_attempted": attempted, "safe_to_retry": false]
        if let uiRestored { body["ui_restored"] = uiRestored }
        if error { body["error"] = phase }
        if let key { body["plan_ref"] = key }
        if let edit {
            let plan = edit.plan
            body["region_ref"] = plan.regionRef.targetRef.rawValue
            func fingerprint(_ value: String) -> String {
                Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
            }
            body["before_fingerprint"] = fingerprint(plan.beforeFingerprint)
            body["after_digest"] = fingerprint(midiRegionNoteDigest(edit.expected, ppq: plan.beforeSnapshot.ppq))
            body["ppq"] = plan.beforeSnapshot.ppq
            body["selected_count"] = plan.selectedCount
            body["note_count"] = edit.expected.count
            body["occurrence"] = edit.occurrence
            body["transform"] = String(describing: plan.transform)
            body["warnings"] = plan.warnings.map { String(describing: $0) }
            func note(_ event: MIDINoteEvent) -> [String: Int64] {
                ["pitch": Int64(event.pitch), "velocity": Int64(event.velocity), "channel": Int64(event.channel),
                 "start_tick": event.startTicks, "length": event.durationTicks]
            }
            body["before"] = note(edit.change.before)
            body["after"] = note(edit.change.after)
            if case let .mismatch(unexpected, missing)? = mismatch {
                body["observed_delta"] = ["unexpected": unexpected.map(note), "missing": missing.map(note)]
            }
        }
        return toolTextResult(HonestContract.jsonString(body), isError: error)
    }

    func handle(_ params: [String: Value], cache: StateCache, router: ChannelRouter,
                trace: TraceID?) async -> CallTool.Result {
        guard case let .string(action)? = params["action"] else { return toolInvalidParamsResult("action required") }
        guard params["region_ref"] != nil || params["plan_ref"] != nil else {
            return toolInvalidParamsResult("region_ref or plan_ref required")
        }
        for (key, value) in params {
            switch (key, value) {
            case ("action", .string), ("plan_ref", .string), ("region_ref", .string),
                 ("velocity", .int), ("pivot", .int), ("scale_percent", .int),
                 ("semitones", .int), ("save_project", .bool): continue
            default: return toolInvalidParamsResult("Invalid transform parameter \(key)")
            }
        }
        guard let project = await cache.currentProjectIdentity() else { return reply("project_unproven", error: true) }
        if action == "preview" {
            guard case let .string(ref)? = params["region_ref"], let request = Self.request(params) else {
                return toolInvalidParamsResult("preview requires region_ref and velocity, semitones or scale_percent with pivot")
            }
            guard let target = SelectedMIDIRegion.editTarget(ref, cache: cache, project: project) else {
                return reply("stale_region_ref", error: true)
            }
            guard let view = EventListReadbackCollector.EditView.capture(),
                  let read = try? await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, restoringViewport: true),
                  let (edit, cell) = try? EventListReadbackCollector.editCell(read: read, target: target, request: request), view.preserved()
            else { return reply("exact_selected_edit_unavailable", error: true) }
            entries = entries.filter { pair in
                guard let owner = pair.value.cache else { return false }
                return SelectedMIDIRegion.editTarget(pair.value.edit.plan.regionRef.targetRef.rawValue,
                    cache: owner, project: pair.value.project) != nil || busy.contains(pair.key)
            }
            guard entries.count < 64 else { return reply("plan_capacity", error: true) }
            let key = "plan_" + UUID().uuidString
            entries[key] = Entry(cache: cache, project: project, edit: edit, request: request, cell: cell)
            return reply("preview", key: key, edit: edit)
        }
        guard case let .string(key)? = params["plan_ref"],
              (action == "status" && params.count == 2) ||
              (["apply", "compensate"].contains(action) && params.count == 3 && params["save_project"] == .bool(true))
        else { return toolInvalidParamsResult("status requires plan_ref, apply and compensate also require save_project=true") }
        guard var entry = entries[key], entry.cache === cache, entry.project == project,
              let target = SelectedMIDIRegion.editTarget(entry.edit.plan.regionRef.targetRef.rawValue,
                  cache: cache, project: project) else { return reply("stale_plan", error: true) }
        guard busy.insert(key).inserted else { return reply("in_progress", key: key, error: true) }
        defer { busy.remove(key) }
        let restoring = action == "compensate"
        let ref = entry.edit.plan.regionRef.targetRef.rawValue
        if action == "status" || (!restoring && entry.attempt != nil) || entry.inverse != nil {
            if !restoring && action != "status" && entry.inverse != nil {
                return reply("already_compensated_or_attempted", key: key, error: true)
            }
            // Never replay an attempt. A historical receipt alone cannot
            // certify the current project, even on an identical retry.
            var verified = false
            var delta = entry.mismatch
            var restored: Bool?
            if ["applied", "restored", "inverse_unknown", "inverse_interrupted"].contains(entry.phase),
               entry.inverse == nil || entry.inverseWitnessed,
               let proof = entry.inverse ?? entry.attempt,
               let view = EventListReadbackCollector.EditView.capture(),
               let read = try? await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, restoringViewport: true),
               read.canonicalNotesComplete, let fresh = read.canonical?.snapshot {
                let result = verifyTransform(plan: proof.edit.plan, observedAfter: fresh, expected: .transform(proof))
                if case .mismatch = result { delta = result }
                restored = view.preserved() && (entry.phase == "restored" || entry.inverse == nil || entry.inverseView?.preserved() == true)
                verified = result == .stateA && restored == true
                if verified && entry.inverse != nil {
                    entry.phase = "restored"
                    entries[key] = entry
                }
            }
            if action != "status" && !verified && ["applied", "restored"].contains(entry.phase) {
                return reply("stale_plan", key: key, edit: entry.inverse?.edit ?? entry.edit, mismatch: delta, uiRestored: restored, error: true)
            }
            let phase = delta == nil ? entry.phase : (entry.inverse == nil ? "apply_mismatch" : "inverse_mismatch")
            return reply(phase, key: key, edit: entry.inverse?.edit ?? entry.edit,
                         mismatch: delta, uiRestored: restored, verified: verified, error: action != "status" && !verified)
        }
        guard let view = EventListReadbackCollector.EditView.capture(),
              let read = try? await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, restoringViewport: true),
              view.preserved(), read.canonicalNotesComplete, let fresh = read.canonical?.snapshot else {
            return reply("stale_or_incomplete_read", key: key, error: true)
        }
        if restoring {
            guard entry.ownsEvent, let attempt = entry.attempt else {
                return reply("inverse_ownership_unproven", key: key, error: true)
            }
            if ["apply_unknown", "apply_interrupted"].contains(entry.phase) {
                let result = verifyTransform(plan: attempt.edit.plan, observedAfter: fresh, expected: .transform(attempt))
                guard result == .stateA else {
                    return reply("interrupted_change_unconfirmed", key: key, edit: entry.edit,
                                 mismatch: result, error: true)
                }
            }
        }
        let inverse = restoring ? entry.edit.inverse(on: fresh) : nil
        guard !restoring || (entry.attempt != nil && inverse != nil),
              let (edit, cell) = try? EventListReadbackCollector.editCell(read: read, target: target,
                  request: entry.request, inverse: inverse, restoreValue: restoring ? entry.cell.original : nil),
              restoring ? (entry.cell.sameEvent(cell) && cell.original == entry.cell.desired) :
                  (entry.cell.sameSelection(cell) && validateApply(plan: entry.edit.plan, currentSnapshot: fresh).isEmpty)
        else {
            let now = try? EventListReadbackCollector.editCell(read: read, target: target,
                request: entry.request, inverse: inverse, restoreValue: restoring ? entry.cell.original : nil).1
            Log.info("Note edit refused: \(action) attempt=\(entry.attempt != nil) inverse=\(inverse != nil) cell=\(now != nil) "
                + "table=\(now.map { CFEqual($0.table, entry.cell.table) } as Any) row=\(now.map { CFEqual($0.row, entry.cell.row) } as Any) "
                + "index=\(entry.cell.index)->\(now?.index as Any) value=\(entry.cell.desired)->\(now?.original as Any)", subsystem: "midi")
            return reply(restoring ? "inverse_conflict" : "stale_plan", key: key, error: true)
        }

        let commit = CommittedNoteEdit(edit)
        guard await cache.currentProjectIdentity() == project,
              SelectedMIDIRegion.editTarget(ref, cache: cache, project: project) != nil,
              let (_, renewed) = try? EventListReadbackCollector.editCell(read: read, target: target,
                  request: entry.request, inverse: inverse, restoreValue: restoring ? entry.cell.original : nil),
              cell.sameSelection(renewed), view.preserved(), !Task.isCancelled,
              OperationTraceContext.claimDeadlineEffect("direct_write", rejectTaskCancellationWithoutContext: true)
        else { return reply("write_refused", key: key, error: true) }
        entry.mismatch = nil
        if restoring {
            entry.inverse = commit
            entry.inverseView = view
        } else { entry.attempt = commit }
        let prefix = restoring ? "inverse" : "apply"
        entry.phase = prefix + "_unknown"
        entries[key] = entry
        let accepted = renewed.submit()
        let witnessed = accepted && renewed.witnessed(edit)
        if restoring {
            entry.inverseWitnessed = witnessed
        } else {
            entry.ownsEvent = Self.ownsChange(submitted: accepted, witnessed: witnessed,
                                              sameRow: entry.cell.sameEvent(renewed))
        }
        entries[key] = entry
        await MIDIDispatcher.recordClaimedWriteBoundary(trace)
        // AX status is not proof. Save only the explicitly authorized project,
        // then require agreement of the saved record and both Event List passes.
        if accepted, await cache.currentProjectIdentity() == project, !Task.isCancelled,
           OperationTraceContext.current?.ownsGate() != false {
            _ = await router.route(operation: "project.save", params: ["path": project.path])
        }
        if !Task.isCancelled,
           let after = try? await SelectedMIDIRegion.readCurrent(cache: cache, reference: ref, restoringViewport: true),
           after.canonicalNotesComplete, let observed = after.canonical?.snapshot {
            let verdict = verifyTransform(plan: edit.plan, observedAfter: observed, expected: .transform(commit))
            switch verdict {
            case .stateA:
                if !witnessed {
                    entry.phase = prefix + "_ownership_unconfirmed"
                } else if restoring {
                    entry.phase = "restored"
                    if let selected = after.soleSelectedIndex, observed.notes.indices.contains(selected),
                       observed.notes[selected] == edit.change.after { view.restoreSelection(afterEditing: selected) }
                } else if let selected = after.soleSelectedIndex, observed.notes.indices.contains(selected),
                          renewed.selectedAfterRead(at: selected), observed.notes[selected] == edit.change.after {
                    entry.phase = "applied"
                } else {
                    entry.ownsEvent = false
                    entry.phase = "apply_selection_unconfirmed"
                }
            case .mismatch:
                entry.mismatch = verdict
                entry.phase = prefix + "_mismatch"
            case .stateBUnverified: break
            }
        }
        if Task.isCancelled && entry.phase == prefix + "_unknown" {
            entry.phase = prefix + "_interrupted"
        }
        let uiRestored = view.preserved()
        if !uiRestored && ["applied", "restored"].contains(entry.phase) {
            entry.phase = prefix + "_ui_unrestored"
        }
        entries[key] = entry
        let verified = ["applied", "restored"].contains(entry.phase)
        return reply(entry.phase, key: key, edit: edit, mismatch: entry.mismatch, uiRestored: uiRestored, attempted: true, verified: verified, error: !verified)
    }
}
