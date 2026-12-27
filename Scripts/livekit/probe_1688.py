#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Generate one size per run from the standard recipe fixture. Time preview and apply.
The 100x figure is the manual time needed for that speedup.
"""
import hashlib
from pathlib import Path
import time

from probe_970 import checkpoint, diagnostic, data, edit, require, run, saved_rows, project, snapshot, stopped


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
        answer = it.receive(pending, limit=130)["result"]
        ack, refused = it.record_reply("system.saga_cancel", params, front, start, answer)
        require(not refused and ack.get("status") == "cancellation_requested"
                and ack.get("idempotency_key") == params["idempotency_key"], f"cancel {ack}")
        while request not in it.pending and it.lines.empty() and time.monotonic() - start < 80:
            seen.update(i for i in indices if it.get(fields[i], "AXDescription") == after[i])
            time.sleep(.005)
    finally:
        answer = it.receive(request, limit=130)["result"]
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
    ids = {ref: before[i]["uuid"] for ref, i in refs.items()}
    channels = {ref: before[i]["channel"] for ref, i in refs.items()}
    if len(set(ids.values())) != len(before) or len(saved) != len(before):
        return "incomplete physical rail"
    live_order = sorted(refs, key=refs.get)
    for step in plan["steps"]:
        if step["kind"] == "move" and step.get("executable"):
            moved = live_order.pop(step["from_position"])
            if moved != step["target_ref"]:
                return "move source differs from preview"
            live_order.insert(step["to_position"], moved)
    if live_order != plan["live_order"] or [ids[r] for r in live_order] != [r["uuid"] for r in saved]:
        return "live order differs from saved UUID order"
    observed = {r["uuid"]: r for r in saved}
    deferred = []
    for step in plan["steps"]:
        if step["kind"] == "rename":
            if observed[ids[step["target_ref"]]]["name"] != step["to"]:
                return "saved name differs from preview"
        elif not step.get("executable"):
            deferred.append(step)
        elif step["kind"] != "move":
            return "unverified live step " + step["kind"]
    if ({s["kind"] for s in plan["steps"]} != {"move", "stack", "color", "rename"}
            or plan.get("copy_only") != deferred):
        return "unaccounted copy steps"
    call = plan.get("copy_call", {})
    options = call.get("organize_plan", {})
    if (call.get("command") != "offline_edit" or call.get("mode") != "organize"
            or call.get("confirmed") is not True or not call.get("destination")
            or len(options.get("digest", "")) != 64
            or options.get("order") != [channels[r] for r in plan["planned_order"]]):
        return plan.get("copy_requirement", "missing bound copy request")
    return True


def inspect(it, before):
    request = dict(scope="whole_project", allow_ui_navigation=True, domains=["tracks", "associations"])
    # Each disposable copy has a new path. Refresh before capturing it.
    it.call("system.refresh_cache")
    for attempt in range(2):
        stopped(it)
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy
                and it.read_tracks() == before, "document or rail changed before inspection")
        report, refused = it.call("project.inspect_session", request)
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


def apply_names(it, params):
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    result = it.receive(request, limit=130)["result"]
    return it.record_reply("project.apply_session_repair", params, front, start, result)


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
        # The mixed fixture naturally cleans only 11 names. Measure 60
        # actual edits on the larger rail, including the seed tracks.
        if size == 60:
            require(len(refs) == size, "missing target for 60-name batch")
            args["overrides"] = [{"target_ref": ref, "name": f"Take {i+1:02d} Final"}
                                 for ref, i in refs.items()]
        full = None
        if cancel:
            plan, refused = it.call("project.organize_plan", dict(args, steps=["name"]))
        else:
            full, refused = it.call("project.organize_plan", args)
            require(it.read_tracks() == before, "live preview changed rail")
            require(not refused and full.get("execution_mode") == "apply_session_repair",
                    f"full plan blocked {full.get('hint') or full.get('live_blocked') or full.get('live_plan', {}).get('reasons')}")
            plan = full["live_plan"]
        if refused:
            print("PLAN_REFUSAL", {k: plan.get(k) for k in ("error", "reason", "snapshot_reason",
                  "association_reason", "missing_track_indices", "hint")}, flush=True)
        require(not refused and plan.get("executable") is True, f"name plan blocked {plan.get('hint', plan.get('blocked_reasons'))}")
        steps = plan["steps"]
        indices = [refs[s["target_ref"]] for s in steps]
        require(len(indices) >= 2 and len(set(indices)) == len(indices), "need distinct rename steps")
        after = before.copy()
        for i, step in zip(indices, steps):
            require(step["kind"] == "name" and before[i] == step["before"]["name"] != step["after"]["name"],
                    f"stale step {step}")
            after[i] = step["after"]["name"]
        if size == 60:
            require(after == [f"Take {i+1:02d} Final" for i in range(size)] and len(indices) == size,
                    "plan does not cover all 60 requested names")
        params = dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True,
                      idempotency_key="organize-" + label)
        if full is not None:
            params = dict(full["apply"])
            require(params.pop("command") == "apply_session_repair" and params["plan_id"] == plan["plan_id"]
                    and params["digest"] == plan["digest"], "apply differs from retained preview")
        stopped(it)
        if cancel:
            interrupt(it, params, steps, indices, before, after)
            results["interruption"] = True
            return
        applied, apply_start = 0, time.monotonic()
        while True:
            reply, refused = apply_names(it, params)
            if not (refused and reply.get("safe_to_retry") is True and reply.get("saga_state") == "running"):
                break
            require(reply.get("digest") == params["digest"] and reply.get("plan_id") == params["plan_id"]
                    and reply.get("idempotency_key") == params["idempotency_key"], "foreign checkpoint")
            done = sum(s["status"] == "done" for s in reply["step_status"])
            require(applied < done < len(steps), "checkpoint without progress")
            receipt(steps, reply["step_status"], ["done"] * done + ["not_run"] * (len(steps)-done))
            expected = before.copy()
            for index in indices[:done]:
                expected[index] = after[index]
            require(it.read_tracks() == expected, "checkpoint differs from the live rail")
            applied = done
            stopped(it)
        print(f"MEASURE apply names={len(steps)} seconds={time.monotonic()-apply_start:.3f}", flush=True)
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
        replay, refused = apply_names(it, params)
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
    stamp, saved = snapshot(dest)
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
            and retry.get("write_attempted") is False and retry.get("mode") == "organize"
            and plan.get("digest") and retry.get("organize", {}).get("digest") == plan["digest"]
            and reply["organize"].get("digest") == plan["digest"],
            f"unrelated retry outcome {retry.get('error')} {retry.get('hint')}")
    receipt(plan["steps"], retry["organize"]["step_status"], ["not_run"] * len(plan["steps"]))
    results["retry"] = True if snapshot(dest) == (stamp, saved) else "copy changed"
    require(it.read_document_count() == 0 and data(source) == original, "retry changed source or left document open")
    results["source-preserved"] = True
    it.note(saved_sha256=hashlib.sha256(saved).hexdigest())


POINTS = ("dry-run", "four-edits", "name", "color", "channel", "depth",
          "source-preserved", "retry")
LIVE = ("live-full", "live-names", "live-retry")
ALL = POINTS + LIVE + ("interruption",)


def measure(it, results, size):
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
    finally:
        results.update({f"{size}-{key}": value for key, value in local.items()})


def main(size):
    return run([f"{size}-{p}" for p in ALL], lambda it, results: measure(it, results, size),
               description=__doc__, timeout_seconds=530)


if __name__ == "__main__":
    raise SystemExit(main(30))
