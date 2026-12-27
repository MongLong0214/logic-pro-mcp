#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Generate both sizes from the standard recipe fixture. Time preview and apply.
The 100x figure is the manual time needed for that speedup.
"""
import hashlib
from pathlib import Path
import time

from recipe_runner import wait_for
from probe_970 import checkpoint, diagnostic, data, edit, require, run, saved_rows, project, stopped, selection_capability


def receipt(steps, statuses, expected):
    ids = [s["id"] for s in steps]
    require(ids and len(set(ids)) == len(ids) == len(statuses) == len(expected)
            and {s["id"]: s["status"] for s in statuses} == dict(zip(ids, expected)),
            f"expected {list(zip(ids, expected))}, received {statuses}")


def interrupt(it, params, steps, indices, before, after):
    fields = [next(c for c in it.ax.children(h) if it.get(c, "AXRole") == "AXTextField")
              for h in it.headers()]
    require([it.get(c, "AXDescription") for c in fields] == before, "changed rail before cancellation")
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    seen = set()
    pending = None
    try:
        while time.monotonic() - start < 60 and it.lines.empty():
            for i in indices:
                if it.get(fields[i], "AXDescription") == after[i]:
                    seen.add(i)
                    if pending is None:
                        require(it.get(fields[indices[-1]], "AXDescription") == before[indices[-1]],
                                "missed interruption window")
                        pending = it.submit("tools/call", {"name": "logic_system", "arguments": {
                            "command": "saga_cancel", "params": {"idempotency_key": params["idempotency_key"]}}})
            time.sleep(.005)
        require(pending is not None, "no change observed before apply returned")
        answer = it.receive(pending)["result"]
        ack, refused = it.record_reply("system.saga_cancel", params, front, start, answer)
        require(not refused and ack.get("status") == "cancellation_requested"
                and ack.get("idempotency_key") == params["idempotency_key"], f"cancel {ack}")
        while request not in it.pending and it.lines.empty() and time.monotonic() - start < 80:
            seen.update(i for i in indices if it.get(fields[i], "AXDescription") == after[i])
            time.sleep(.005)
    finally:
        answer = it.receive(request)["result"]
        reply, _ = it.record_reply("project.apply_session_repair", params, front, start, answer)
    final = it.read_tracks()
    require(reply.get("digest") == params["digest"] and reply.get("idempotency_key") == params["idempotency_key"]
            and 0 < len(seen) < len(indices)
            and reply.get("final_disposition") in ("stopped_fully_compensated", "stopped_with_residuals"),
            f"no verified interruption, observed {seen}, disposition {reply.get('final_disposition')}")
    require(len(final) == len(before) and all(v in (before[i], after[i]) for i, v in enumerate(final)),
            f"unexpected rail {final}")
    expected = ["residual" if final[i] == after[i] else "recovered" if i in seen else "not_run"
                for i in indices]
    it.note(observed_changes=sorted(seen), final=final, expected=expected)
    require("not_run" in expected, "no remaining step")
    receipt(steps, reply["step_status"], expected)


def compare_full(plan, refs, before, saved):
    palette = dict(red=73, orange=75, yellow=77, green=81, cyan=85, blue=16, purple=20, pink=24)
    ids = {ref: before[i]["uuid"] for ref, i in refs.items()}
    observed = {r["uuid"]: r for r in saved}
    gaps = []
    kinds = {s["kind"] for s in plan["steps"]}
    for kind in {"rename", "move", "color", "stack"} - kinds:
        gaps.append("missing " + kind)
    if [ids[r] for r in plan["planned_order"]] != [r["uuid"] for r in saved if r["uuid"] in ids.values()]:
        gaps.append("order")
    for step in plan["steps"]:
        if step["kind"] == "stack":
            members = [ids[r] for r in step["members"]]
            first = next(i for i, r in enumerate(saved) if r["uuid"] == members[0])
            end = first + len(members)
            if (first == 0 or saved[first-1]["depth"] != 0 or saved[first-1]["uuid"] in ids.values()
                    or [r["uuid"] for r in saved[first:end] if r["depth"] == 1] != members
                    or (end < len(saved) and saved[end]["depth"] != 0)):
                gaps.append("stack " + step["group"])
        elif step["kind"] in ("rename", "color"):
            row = observed[ids[step["target_ref"]]]
            if step["kind"] == "rename" and row["name"] != step["to"]:
                gaps.append("name " + row["channel"])
            if step["kind"] == "color" and row["color"] != palette[step["color"]]:
                gaps.append("color " + row["channel"])
    blocked = sorted({s["kind"] for s in plan["steps"] if not s.get("executable")})
    if gaps or blocked or plan.get("execution_mode") == "dry_run_only":
        return f"disabled={blocked}, differences={len(gaps)} {gaps[:5]}"
    return True


def mixer_owner(it, mixer):
    focus = it.get(it.app(), "AXFocusedUIElement")
    parent = it.get(focus, "AXParent") if focus is not None else None
    children = it.get(mixer, "AXSelectedChildren")
    def describe(area):
        if area is None:
            return None
        return dict(role=it.get(area, "AXRole"), description=it.get(area, "AXDescription"),
                    frame=it.ax.frame(area), capability=selection_capability(it, area),
                    items=sum(it.get(c, "AXRole") == "AXLayoutItem" for c in it.ax.children(area)))
    return dict(project=describe(mixer), focus_parent=describe(parent), same_parent=parent == mixer,
                focus_role=it.get(focus, "AXRole") if focus is not None else None,
                focus_is_selection=focus is not None and children is not None and list(children) == [focus])


def measure_selection(it, before):
    # Only after a failed plan on the disposable copy. A native settable
    # answer, a write acknowledgement and reciprocal selection are distinct.
    def owned():
        stopped(it)
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy
                and it.read_tracks() == before, "lost disposable project or rail")
        area, = it.project_mixers(it.window())
        return area

    mixer = owned()
    prior, = it.read_tracks_selected()
    original, = it.get(mixer, "AXSelectedChildren") or []
    strips = list(it.named_strips(mixer))
    require([e for n, e in strips if n == before[prior]] == [original], "ambiguous original selection")
    index = 0 if prior else 1
    target, = [e for n, e in strips if n == before[index]]
    require(before.count(before[index]) == 1 and target != original, "ambiguous challenge")

    def select(name, element):
        require(owned() == mixer and element in it.ax.children(mixer), "mixer changed")
        evidence = dict(phase=name, capability=selection_capability(it, mixer))
        evidence["write"] = it.ax.set(mixer, "AXSelectedChildren", [element])
        expected_header = index if name == "challenge" else prior
        evidence["headers"], evidence["strip_matches"] = wait_for(
            lambda: (it.read_tracks_selected(), list(it.get(mixer, "AXSelectedChildren") or []) == [element]),
            lambda result: result == ([expected_header], True), 2)
        evidence["owner"] = mixer_owner(it, mixer)
        it.note(mixer_selection=evidence)
        print("MIXER_SELECT", evidence, flush=True)
        return evidence

    try:
        select("challenge", target)
    finally:
        evidence = select("restore", original)
    require(evidence["headers"] == [prior] and evidence["strip_matches"], "selection not restored")


def inspect(it, before):
    request = dict(scope="whole_project", allow_ui_navigation=True, domains=["tracks", "strips", "associations"])
    # Each disposable copy has a new path. Refresh before capturing it.
    it.call("system.refresh_cache")
    for attempt in range(2):
        stopped(it)
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy
                and it.read_tracks() == before, "document or rail changed before inspection")
        mixer, = it.project_mixers(it.window())
        capability = mixer_owner(it, mixer)
        report, refused = it.call("project.inspect_session", request)
        current, = it.project_mixers(it.window())
        observed = dict(before=capability, after=mixer_owner(it, current), same_owner=current == mixer)
        it.note(inspection_mixer=observed)
        print("INSPECTION_MIXER", observed, flush=True)
        if not refused:
            summary = {k: (report[k].get("coverage"), report[k].get("reasons"))
                       for k in ("tracks", "strips", "associations")}
            print("INSPECTION", report["snapshot_id"], summary, report.get("ui_effects"), flush=True)
            return report
        reason = report.get("retention_failure")
        detail = {k: report.get(k) for k in ("error", "hint", "retention_failure", "report_bytes",
                                              "retention_limit_bytes", "ui_effects")}
        print("INSPECTION", attempt + 1, detail, flush=True)
        checkpoint(it, "inspection refused", window=True)
        if (attempt or reason not in ("epochChanged", "pathChanged")
                or report.get("error") != "stale_snapshot" or report.get("write_attempted") is not False
                or report.get("ui_effects", {}).get("restoration") != "restored"):
            raise RuntimeError(f"inspection refused {detail}")
        # The server can still hold the previous closed copy. Never reuse a
        # rejected snapshot or replay an apply request to recover from this.
        stopped(it)
        it.call("system.refresh_cache")


def check_live(it, source, size, results, cancel):
    label = ("cancel-" if cancel else "apply-") + str(size)
    with project(it, source, label):
        rows = saved_rows(data(it.copy))
        before = it.read_tracks()
        require(len(rows) == size and before == [r["name"] for r in rows], "incomplete initial AX rail")
        initial, start = it.number, time.monotonic()
        report = inspect(it, before)
        args = {"snapshot_id": report["snapshot_id"]}
        refs = {r["track_ref"]: r["track_index"] for r in report["tracks"]["rows"] if r.get("track_ref")}
        require(len(refs) == len(set(refs.values())) and all(0 <= i < size for i in refs.values()),
                "ambiguous inspected row indices")
        if not cancel:
            full, refused = it.call("project.organize_plan", args)
            require(it.read_tracks() == before, "live preview changed rail")
            results["live-full"] = full.get("hint", "preview refused") if refused else "no verified open-session result"
            if refused:
                full = None
        plan, refused = it.call("project.organize_plan", dict(args, steps=["name"]))
        if refused:
            print("PLAN_REFUSAL", {k: plan.get(k) for k in ("error", "reason", "snapshot_reason",
                  "association_reason", "missing_track_indices", "hint")}, flush=True)
        effects = report.get("ui_effects", {})
        if (refused and effects.get("reason") == "association_selection_unverified"
                and effects.get("restoration") == "restored"):
            checkpoint(it, "selection unverified", window=True)
            measure_selection(it, before)
        require(not refused and plan.get("executable") is True, f"name plan blocked {plan.get('hint', plan.get('blocked_reasons'))}")
        steps = plan["steps"]
        indices = [refs[s["target_ref"]] for s in steps]
        require(len(indices) >= 2 and len(set(indices)) == len(indices), "need distinct rename steps")
        after = before.copy()
        for i, step in zip(indices, steps):
            require(step["kind"] == "name" and before[i] == step["before"]["name"] != step["after"]["name"],
                    f"stale step {step}")
            after[i] = step["after"]["name"]
        params = dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True,
                      idempotency_key="organize-" + label)
        stopped(it)
        if cancel:
            interrupt(it, params, steps, indices, before, after)
            results["interruption"] = True
            return
        reply, refused = it.call("project.apply_session_repair", params)
        elapsed = time.monotonic()-start
        print(f"MEASURE live_names tracks={size} seconds={elapsed:.3f} calls={it.number-initial} manual_seconds_for_100x={100*elapsed:.3f}", flush=True)
        require(not refused and reply.get("digest") == plan["digest"] and reply.get("verified") is True
                and reply.get("final_disposition") == "completed_verified"
                and reply.get("duplicate") is False, f"apply {reply.get('final_disposition')}")
        receipt(steps, reply["step_status"], ["done"]*len(steps))
        require(it.read_tracks() == after, "live AX rail differs from planned names")
        stopped(it)
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy,
                "refusing to save foreign document")
        it.save_rail(force=True)
        actual = saved_rows(data(it.copy))
        it.note(live_saved=actual)
        if full is not None:
            results["live-full"] = compare_full(full, refs, rows, actual)
        require(actual == [dict(r, name=n) for r, n in zip(rows, after)],
                "Logic save differs in names, order, identity, hierarchy or colours")
        results["live-names"] = True
        replay, refused = it.call("project.apply_session_repair", params)
        require(not refused and replay.get("duplicate") is True and replay.get("verified") is True
                and replay.get("final_disposition") == "completed_verified" and replay.get("digest") == plan["digest"]
                and it.read_tracks() == after and saved_rows(data(it.copy)) == actual, "incorrect live replay")
        receipt(steps, replay["step_status"], ["done"]*len(steps))
        results["live-retry"] = True


def fixture_edits(rows, size):
    anchor = next(r["channel"] for r in rows if r["depth"] == 0 and r["channel"].startswith("Audio "))
    groups = ("Pad", "Kick", "Lead Vox", "Bass", "Gitarre", "피아노", "Violin", "Riser", "Snare", "Take")
    return [dict(field="track_create", value="audio", after=anchor,
                 name=(f"{groups[i % len(groups)]}_{i+1:02d}.wav" if i < 12 else f"{groups[i % len(groups)]} {i+1:02d}"))
            for i in range(size - len(rows))]


def check_saved(it, source, size, results):
    dest = it.work / f"Organized-{size}.logicx"
    original = data(source)
    before = saved_rows(original)
    require(len(before) == size, f"found {len(before)} tracks")
    initial = it.number
    start = time.monotonic()
    plan, refused = it.call("project.organize_plan", {"path": str(source)})
    require(not refused and plan.get("result") and plan.get("apply"), "missing preview")
    require(data(source) == original and not dest.exists(), "preview wrote a project")
    for step in plan["steps"]:
        if step["kind"] == "stack" and not step["possible"]:
            print("STACK_REFUSED", size, step["name"], step.get("reason"), flush=True)
    results["dry-run"] = True
    edits = dict(plan["apply"], destination=str(dest), confirmed=True)
    require(edits.get("source") == str(source) and edits.get("mode") == "organize"
            and set(edits) == {"mode", "source", "destination", "confirmed", "organize_plan"},
            "unexpected apply parameters")
    reply, refused = it.call("project.offline_edit", edits)
    elapsed = time.monotonic()-start
    calls = it.number - initial
    require(it.read_document_count() == 0, "document left open")
    require(not refused and reply.get("state") == "A" and reply.get("success") is True
            and reply.get("verified") is True and reply.get("organize", {}).get("matches_plan") is True,
            f"unverified apply {reply.get('error')} {reply.get('hint')}")
    receipt(plan["steps"], reply["organize"]["step_status"],
            ["done" if s["possible"] else "not_run" for s in plan["steps"]])
    saved = data(dest)
    actual = saved_rows(saved)
    it.note(seconds=elapsed, calls=calls, tracks=len(before), actual=actual)
    print(f"MEASURE tracks={size} seconds={elapsed:.3f} calls={calls} manual_seconds_for_100x={100*elapsed:.3f}", flush=True)
    require(len(actual) == len(plan["result"]), f"unexpected count {len(actual)}")
    for field in ("name", "color", "channel", "depth"):
        mismatches = [(i, a[field], b[field]) for i, (a, b) in enumerate(zip(actual, plan["result"]))
                      if a[field] != b[field]]
        results[field] = mismatches[:3] or True
    original_ids = [r["uuid"] for r in before]
    landed = {r["uuid"]: r for r in actual}
    require(len(landed) == len(actual) and len(set(original_ids)) == len(original_ids)
            and set(original_ids) <= landed.keys(), "missing or ambiguous physical tracks")
    require(all(landed[r["uuid"]][k] == r[k] for r in before for k in ("channel", "row_uuid")),
            "channel or arrange row reassigned")
    changed = [k for k in ("name", "color", "depth") if any(
        landed[r["uuid"]][k] != r[k] for r in before)]
    reordered = original_ids != [uid for uid in landed if uid in original_ids]
    results["four-edits"] = (True if len(actual) > len(before) and len(changed) == 3 and reordered
                             else f"observed changes {changed}, reordered={reordered}")
    retry, refused = it.call("project.offline_edit", edits)
    require(refused and retry.get("state") == "C" and retry.get("error") == "invalid_params"
            and retry.get("write_attempted") is False and "destination must be a new" in retry.get("hint", ""),
            f"unrelated retry outcome {retry.get('error')} {retry.get('hint')}")
    results["retry"] = True if data(dest) == saved else "copy changed"
    require(it.read_document_count() == 0 and data(source) == original, "retry changed source or left document open")
    results["source-preserved"] = True
    it.note(saved_sha256=hashlib.sha256(saved).hexdigest())


POINTS = ("dry-run", "four-edits", "name", "color", "channel", "depth",
          "source-preserved", "retry")
LIVE = ("live-full", "live-names", "live-retry")
ALL = POINTS + LIVE + ("interruption",)


def measure(it, results):
    for size in (30, 60):
        local = {}
        try:
            edits = fixture_edits(saved_rows(data(it.seed)), size)
            source = edit(it, it.seed, f"Input-{size}", edits)
            for points, check, args in [(POINTS, check_saved, ()), (LIVE, check_live, (False,)),
                                        (("interruption",), check_live, (True,))]:
                try:
                    check(it, source, size, local, *args)
                except TimeoutError:
                    raise
                except Exception as exc:
                    reason = diagnostic(exc)
                    checkpoint(it, "check failed", window=True)
                    for point in points:
                        local.setdefault(point, reason)
                    if all(local.get(p) is True for p in points):
                        local[points[-1]] = reason
        except TimeoutError:
            raise
        except Exception as exc:
            reason = diagnostic(exc)
            checkpoint(it, "fixture failed", window=True)
            for point in ALL:
                local.setdefault(point, reason)
        results.update({f"{size}-{key}": value for key, value in local.items()})


if __name__ == "__main__":
    raise SystemExit(run([f"{size}-{p}" for size in (30, 60) for p in ALL], measure, description=__doc__))
