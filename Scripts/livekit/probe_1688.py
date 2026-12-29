#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Generate one size per run from the standard recipe fixture. Time preview and apply.
The 100x figure is the manual time needed for that speedup.
"""
import hashlib
from pathlib import Path
import shutil
import time

from probe_970 import checkpoint, diagnostic, data, document, edit, require, run, saved_rows, project, snapshot, stopped


def receipt(steps, statuses, expected):
    ids = [s["id"] for s in steps]
    require(ids and len(set(ids)) == len(ids) == len(statuses) == len(expected)
            and {s["id"]: s["status"] for s in statuses} == dict(zip(ids, expected)),
            f"expected {list(zip(ids, expected))}, received {statuses}")


def interrupt(it, params, steps, indices, before, after, rows, refs):
    colors = [s for s in steps if s["kind"] == "color"]
    require(colors, "cancellation requires a mixed plan")
    colored = [dict(r) for r in rows]
    for step in colors[0]["colors"]:
        colored[refs[step["target_ref"]]]["color"] = step["after"]["color"]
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
                        require(saved_rows(data(it.copy)) == colored, "saved colors do not match the completed prefix")
                        pending = it.submit("tools/call", {"name": "logic_system", "arguments": {
                            "command": "saga_cancel", "params": {"idempotency_key": params["idempotency_key"]}}})
            time.sleep(.005)
        require(pending is not None, "no change observed before apply returned")
        answer = it.receive(pending, limit=260)["result"]
        ack, refused = it.record_reply("system.saga_cancel", params, front, start, answer)
        require(not refused and ack.get("status") == "cancellation_requested"
                and ack.get("idempotency_key") == params["idempotency_key"], f"cancel {ack}")
        while request not in it.pending and it.lines.empty() and time.monotonic() - start < 80:
            seen.update(i for i in indices if it.get(fields[i], "AXDescription") == after[i])
            time.sleep(.005)
    finally:
        answer = it.receive(request, limit=260)["result"]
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
    saved = saved_rows(data(it.copy))
    statuses = ["recovered" if saved == rows else "residual"]
    require(all(row == rows[i] or row == colored[i] for i, row in enumerate(saved)), "other saved edits after cancel")
    expected = statuses + expected
    it.note(observed_changes=sorted(seen), final=final, expected=expected)
    require("not_run" in expected, "no remaining step")
    receipt(steps, reply["step_status"], expected)


def compare_full(plan, refs, before, saved, original_routes, routes):
    ids = {ref: before[i]["uuid"] for ref, i in refs.items()}
    if len(set(ids.values())) != len(before) or len({r["uuid"] for r in saved}) != len(saved):
        return "ambiguous physical rail"
    order = sorted(refs, key=refs.get)
    expected = {ref: dict(before[i]) for ref, i in refs.items()}
    stacks = []
    for step in plan["steps"]:
        kind, ref = step["kind"], step.get("target_ref")
        if not step.get("executable"):
            return "unexecuted action " + str(step)
        if kind == "move":
            if step["via"] != "sort_verified" or order.pop(step["from_position"]) != ref:
                return "wrong native sort source"
            order.insert(step["to_position"], ref)
        elif kind == "rename":
            expected[ref]["name"] = step["to"]
        elif kind == "color":
            expected[ref]["color"] = step["after"]
        elif kind == "stack":
            stacks.append(step["members"])
            for member in step["members"]:
                expected[member]["depth"] = 1
        else:
            return "unexpected live action " + kind
    groups = [[ref for ref in sorted(refs, key=refs.get) if before[refs[ref]]["name"].startswith(label)]
              for label in ("Lead_Vox_", "Snare_")]
    if any(expected[ref]["color"] != color for group, color in zip(groups, (73, 77)) for ref in group):
        return "incorrect fixture palette"
    if stacks != groups or order != groups[0] + groups[1] or plan.get("copy_only") or order != plan["live_order"]:
        return "missing stack or inconsistent order or deferrals"
    if {s["kind"] for s in plan["steps"]} != {"move", "stack", "color", "rename"}:
        return "incomplete mixed preview"
    members = {group[0]: group for group in stacks}
    rerouted = set()
    cursor = 0
    for i, ref in enumerate(order):
        if ref in members:
            group = members[ref]
            if (order[i:i+len(group)] != group or cursor >= len(saved)
                    or saved[cursor]["name"] != ("Vocals" if group == groups[0] else "Drums")
                    or saved[cursor]["depth"] != 0 or saved[cursor]["uuid"] in ids.values()
                    or (cursor+1+len(group) < len(saved) and saved[cursor+1+len(group)]["depth"] != 0)):
                return "wrong stack boundary " + ref
            if plan["stack_type"] == "summing":
                bus = routes[saved[cursor]["uuid"]][1]
                sources = {ids[r] for r in group}
                outputs = {original_routes[uid][0] for uid in sources}
                receiver = saved[cursor]["uuid"]
                if (not int(bus, 16) or len(outputs) != 1 or not int(routes[receiver][0], 16)
                        or routes[receiver][0] not in outputs or routes[receiver][0] == bus
                        or [uid for uid, (_, incoming) in routes.items() if incoming == bus] != [receiver]
                        or {uid for uid, (out, _) in routes.items() if out == bus} != sources
                        or any(routes[uid][0] != bus for uid in sources)
                        or any(routes[uid][0] == bus for uid in ids.values() if uid not in sources)):
                    return "unverified summing route " + ref
                rerouted.update(sources)
            cursor += 1
        if cursor >= len(saved) or saved[cursor] != expected[ref]:
            return "wrong saved row " + ref
        cursor += 1
    for uid in ids.values():
        if routes[uid][1] != original_routes[uid][1] or (uid not in rerouted and routes[uid] != original_routes[uid]):
            return "unrequested routing change " + uid
    if cursor != len(saved):
        return "unplanned new rows"
    return True


def inspect(it, before):
    request = dict(scope="whole_project", allow_ui_navigation=True, domains=["tracks", "associations", "color"])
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
    result = it.receive(request, limit=260)["result"]
    return it.record_reply("project.apply_session_repair", params, front, start, result)


def check_live(it, source, size, results, cancel):
    label = ("cancel-" if cancel else "apply-") + str(size)
    with project(it, source, label):
        original_routes = {}
        rows = saved_rows(data(it.copy), routes=original_routes)
        before = it.read_tracks()
        require(len(rows) == size and before == [r["name"] for r in rows], "incomplete initial AX rail")
        initial, start = it.number, time.monotonic()
        report = inspect(it, before)
        args = {"snapshot_id": report["snapshot_id"]}
        refs = {r["track_ref"]: r["track_index"] for r in report["tracks"]["rows"] if r.get("track_ref")}
        require(len(refs) == len(set(refs.values())) and all(0 <= i < size for i in refs.values()),
                "ambiguous inspected row indices")
        requested = [r["name"].removesuffix(".wav").replace("_", " ") for r in rows]
        if cancel:
            requested = [f"Take {i+1:02d} Final" for i in range(size)]
            args["steps"] = ["name", "color"]
            args["overrides"] = [dict(target_ref=ref, name=f"Take {i+1:02d} Final", group="other",
                **({"color": "red" if rows[i]["color"] != 73 else "green"} if i == 0 else {}))
                for ref, i in refs.items()]
        elif size == 60:
            args["stack_type"] = "summing"
        full, refused = it.call("project.organize_plan", args)
        require(it.read_tracks() == before, "live preview changed rail")
        require(not refused and full.get("execution_mode") == "apply_session_repair",
                f"full plan blocked {full.get('hint') or full.get('live_blocked') or full.get('live_plan', {}).get('reasons')}")
        plan = full["live_plan"]
        require(not refused and plan.get("executable") is True, f"name plan blocked {plan.get('hint', plan.get('blocked_reasons'))}")
        steps = plan["steps"]
        colors = [s for s in steps if s["kind"] == "color"]
        names = [s for s in steps if s["kind"] == "name"]
        layout = [s for s in steps if s["kind"] in ("sort", "stack")]
        require(colors and steps == colors + names + layout and plan.get("save") is True
                and plan.get("save_scope") and "save" not in full["apply"],
                "save scope must be bound to the approved color and name plan")
        if not cancel:
            require(any(s["kind"] == "stack" and s["stack"] == args.get("stack_type", "folder")
                        for s in layout), "no executable stack")
            require(layout[0]["kind"] == "sort" and layout[0]["after"] == full["planned_order"],
                        "missing exact native sort")
        colored = [dict(r) for r in rows]
        require(len(colors) == 1, "expected a single color step")
        for step in colors[0]["colors"]:
            i = refs[step["target_ref"]]
            require(colored[i]["color"] == step["before"]["color"] != step["after"]["color"], "wrong starting color")
            colored[i]["color"] = step["after"]["color"]
        indices = [refs[s["target_ref"]] for s in names]
        require(len(indices) >= 2 and len(set(indices)) == len(indices), "need distinct rename steps")
        after = before.copy()
        for i, step in zip(indices, names):
            require(step["kind"] == "name" and before[i] == step["before"]["name"] != step["after"]["name"],
                    f"stale step {step}")
            after[i] = step["after"]["name"]
        require(after == requested and len(indices) == size,
                    "plan does not cover the requested names")
        params = dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True,
                      idempotency_key="organize-" + label)
        if full is not None:
            params = dict(full["apply"])
            require(params.pop("command") == "apply_session_repair" and params["plan_id"] == plan["plan_id"]
                    and params["digest"] == plan["digest"], "apply differs from retained preview")
        stopped(it)
        if cancel:
            interrupt(it, params, steps, indices, before, after, rows, refs)
            results["interruption"] = True
            return
        applied, apply_start = 0, time.monotonic()
        while True:
            call_start = time.monotonic()
            reply, refused = apply_names(it, params)
            completed = sum(s["status"] == "done" for s in reply.get("step_status", []))
            print(f"MEASURE apply_call seconds={time.monotonic()-call_start:.3f} done={completed} new={completed-applied}", flush=True)
            if not (refused and reply.get("safe_to_retry") is True and reply.get("saga_state") == "running"):
                break
            require(reply.get("digest") == params["digest"] and reply.get("plan_id") == params["plan_id"]
                    and reply.get("idempotency_key") == params["idempotency_key"], "foreign checkpoint")
            done = sum(s["status"] == "done" for s in reply["step_status"])
            require(applied < done < len(steps), "checkpoint without progress")
            receipt(steps, reply["step_status"], ["done"] * done + ["not_run"] * (len(steps)-done))
            expected = before.copy()
            partial = [dict(r) for r in rows]
            for step in colors[0]["colors"] if done else []:
                index = refs[step["target_ref"]]
                partial[index]["color"] = step["after"]["color"]
            require(saved_rows(data(it.copy)) == partial, "saved checkpoint differs from color receipts")
            for index in indices[:max(0, done-len(colors))]:
                expected[index] = after[index]
            if done <= len(colors) + len(names):
                require(it.read_tracks() == expected, "checkpoint differs from the live rail")
            applied = done
            stopped(it)
        print(f"MEASURE apply colors={len(colors[0]['colors'])} saves={reply.get('saves')} names={len(names)} seconds={time.monotonic()-apply_start:.3f}", flush=True)
        elapsed = time.monotonic()-start
        print(f"MEASURE live_mixed tracks={size} seconds={elapsed:.3f} calls={it.number-initial} manual_seconds_for_100x={100*elapsed:.3f}", flush=True)
        require(not refused and reply.get("digest") == plan["digest"] and reply.get("verified") is True
                and reply.get("final_disposition") == "completed_verified"
                and reply.get("duplicate") is False, f"apply {reply.get('final_disposition')}")
        receipt(steps, reply["step_status"], ["done"]*len(steps))
        visible = it.read_tracks()
        stopped(it)
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy,
                "refusing to save foreign document")
        require(not document(it), "mixed plan returned success with unsaved changes")
        routes = {}
        actual = saved_rows(data(it.copy), routes=routes)
        it.note(live_saved=actual)
        if full is not None:
            results["live-full"] = compare_full(full, refs, rows, actual, original_routes, routes)
        by_uuid = {r["uuid"]: r for r in actual}
        require([by_uuid[r["uuid"]]["name"] for r in rows] == after
                and [n for n in visible if n in after] == [r["name"] for r in actual if r["name"] in visible and r["name"] in after]
                and all(r["name"] in visible for r in actual if r["depth"] == 0),
                "Logic save differs in names, order, identity, hierarchy or colours")
        results["live-names"] = True
        generation = hashlib.sha256(data(it.copy)).digest()
        replay, refused = apply_names(it, params)
        require(not refused and replay.get("duplicate") is True and replay.get("verified") is True
                and replay.get("final_disposition") == "completed_verified" and replay.get("digest") == plan["digest"]
                and it.read_tracks() == visible and hashlib.sha256(data(it.copy)).digest() == generation
                and not document(it), "incorrect live replay")
        receipt(steps, replay["step_status"], ["done"]*len(steps))
        results["live-retry"] = True
        if size in (30, 60):
            fresh = inspect(it, visible)
            again, refused = it.call("project.organize_plan", dict(args, snapshot_id=fresh["snapshot_id"]))
            require(not refused and again.get("live_plan", {}).get("steps") == []
                    and hashlib.sha256(data(it.copy)).digest() == generation and not document(it),
                    f"second plan changed the session or proposed work: {again.get('hint')}")
            results["live-replan"] = True


def fixture_edits(rows, size):
    anchor = next(r["channel"] for r in rows if r["depth"] == 0 and r["channel"].startswith("Audio "))
    groups = ("Pad", "Kick", "Lead Vox", "Bass", "Gitarre", "피아노", "Violin", "Riser", "Snare", "Take")
    return [dict(field="track_create", value="audio", after=anchor,
                 name=(f"{groups[i % len(groups)]}_{i+1:02d}.wav" if i < 12 else f"{groups[i % len(groups)]} {i+1:02d}"))
            for i in sorted(range(size - len(rows)), key=lambda i: i % len(groups))]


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
LIVE = ("live-full", "live-names", "live-retry", "live-replan")
ALL = POINTS + LIVE + ("interruption",)


def live_fixture(it, source, size):
    # Independent native inverse: ascending physical audio channels. Two interleaved
    # groups have a known lexical permutation before any live preview is requested.
    # The recipe fixture has a region on an instrument track, and an offline delete takes empty tracks only.
    with project(it, it.seed, "Empty"):
        tracks = it.read_tracks()
        it.steps([{"regions": "first"}], {})
        require(it.read_regions_selected() == 1, "fixture region not selected")
        it.call("edit.delete")
        require(not it.regions() and it.read_tracks() == tracks, "fixture region not removed")
        it.save_rail(force=True)
        source = it.work / "Empty.logicx"
        shutil.copytree(it.copy, source)
    rows = saved_rows(data(source))
    remove = [dict(field="track_delete", channel=r["channel"]) for r in rows if r["channel"].startswith("Inst ")]
    if remove:
        source = edit(it, source, "AudioOnly", remove)
        source = edit(it, source, "Refill", fixture_edits(saved_rows(data(source)), size))
    channels = sorted((r["channel"] for r in saved_rows(data(source))), key=lambda c: int(c.split()[1]))
    require(len(channels) == size and all(c.startswith("Audio ") for c in channels), "missing audio channels")
    edits = []
    for i, channel in enumerate(channels):
        stem, color = ("Lead_Vox", 73) if i % 2 == 0 else ("Snare", 77)
        edits.extend([dict(field="track_name", channel=channel, value=f"{stem}_{i+1:02d}.wav"),
                      dict(field="track_color", channel=channel, value=81 if i < 3 else color)])
    for i in range(0, len(edits), 48):
        source = edit(it, source, f"Names-{i}", edits[i:i+48])
    if [r["channel"] for r in saved_rows(data(source))] != channels:
        order, refused = it.call("project.organize_plan", dict(path=str(source), steps=["order"], order=channels))
        require(not refused and order.get("apply"), "cannot establish audio order")
        dest = it.work / "ChannelOrder.logicx"
        reply, refused = it.call("project.offline_edit", dict(order["apply"], destination=str(dest), confirmed=True))
        require(not refused and reply.get("verified") is True, "order preparation failed")
        source = dest
    require([r["channel"] for r in saved_rows(data(source))] == channels, "audio order differs")
    return source


def measure(it, results, size):
    local = {}
    try:
        edits = fixture_edits(saved_rows(data(it.seed)), size)
        source = edit(it, it.seed, f"Input-{size}", edits)
        for points, check, args in [(POINTS, check_saved, ()), (LIVE, check_live, (False,)),
                                    (("interruption",), check_live, (True,))]:
            try:
                if points == LIVE:
                    source = live_fixture(it, source, size)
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
