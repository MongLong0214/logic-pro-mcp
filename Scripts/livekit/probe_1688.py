#!/usr/bin/env python3
"""Run under LIVE.lock with Logic 13 running without documents.
Generate one size per run from the standard recipe fixture. Time preview and apply.
The 100x figure is the manual time needed for that speedup.
"""
from contextlib import contextmanager
import hashlib
import json
import subprocess
from pathlib import Path
import shutil
import sys
import time

from probe_2057 import stop_server
from probe_slot_kinds import owned
from recipe_runner import Live
from probe_970 import checkpoint, diagnostic, data, document, edit, require, run, saved_rows, project, snapshot, stopped, wait_for


def receipt(steps, statuses, expected):
    ids = [s["id"] for s in steps]
    require(ids and len(set(ids)) == len(ids) == len(statuses) == len(expected)
            and {s["id"]: s["status"] for s in statuses} == dict(zip(ids, expected)),
            f"expected {list(zip(ids, expected))}, received {statuses}")


def interrupt(it, params, steps, indices, before, after, rows, refs):
    original_selection = it.read_tracks_selected()
    moved = False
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
            moved |= it.read_tracks_selected() != original_selection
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
    selected = it.read_tracks_selected()
    status = reply.get("view", {}).get("selection")
    require(reply.get("run") == "stopped" and reply.get("safe_to_retry") is False
            and reply.get("next_action") == "inspect_and_plan_again"
            and (status == "changed" if selected != original_selection else
                 status == "restored" if moved else status in ("unchanged", "restored")),
            f"stopped view mismatch {status} {original_selection} -> {selected}")
    require(reply.get("digest") == params["digest"] and reply.get("idempotency_key") == params["idempotency_key"]
            and 0 < len(seen) < len(indices)
            and reply.get("final_disposition") == "stopped_fully_compensated" and reply.get("saved_during_undo") is True,
            f"no verified interruption, observed {seen}, disposition {reply.get('final_disposition')}")
    require(saved_rows(data(it.copy)) == rows and final == before, "cancel left changed names or saved colors")
    # The colors are one step, saved together.
    expected = ["recovered"] + ["recovered" if i in seen else "not_run" for i in indices]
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
            require(reply.get("run") == "in_progress" and reply.get("next_action") == "repeat_same_key"
                    and reply.get("error") == "operation_timeout", "incorrect continuation advice")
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
        require(reply.get("run") == "finished" and reply.get("safe_to_retry") is False
                and reply.get("next_action") == "none", "incorrect completion advice")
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
        require(all(replay.get(k) == reply.get(k) for k in ("view", "run", "safe_to_retry", "next_action")),
                "replayed run advice differs")
        require(not refused and replay.get("duplicate") is True and replay.get("verified") is True
                and replay.get("final_disposition") == "completed_verified" and replay.get("digest") == plan["digest"]
                and it.read_tracks() == visible and hashlib.sha256(data(it.copy)).digest() == generation
                and not document(it), "incorrect live replay")
        receipt(steps, replay["step_status"], ["done"]*len(steps))
        results["live-retry"] = True
        if size in (30, 60):
            fresh = inspect(it, visible)
            again, refused = it.call("project.organize_plan", dict(args, snapshot_id=fresh["snapshot_id"]))
            require(not refused and again.get("execution_mode") == "no_changes" and again.get("steps") == []
                    and "apply" not in again and it.read_tracks() == visible
                    and hashlib.sha256(data(it.copy)).digest() == generation and not document(it),
                    f"second plan changed the session or proposed work: {again.get('hint')}")
            require(again.get("summary", {}).get("changed") == 0, "nonzero second preview")
            results["live-replan"] = True
        if size == 30:
            shutil.copytree(it.copy, it.work / "Finished.logicx")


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
EXTRA = ("capture-current", "explicit-name", "incremental")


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
        checks = [(POINTS, check_saved, ()), (LIVE, check_live, (False,)),
                  (("interruption",), check_live, (True,))]
        if size == 30:
            checks.extend([(("capture-current",), one_call, ()), (("explicit-name",), explicit_name, ()),
                           (("incremental",), incremental, ())])
        for points, check, args in checks:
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
        for point in ALL + (EXTRA if size == 30 else ()):
            local.setdefault(point, reason)
    finally:
        results.update({f"{size}-{key}": value for key, value in local.items()})


def incremental(it, source, size, results):
    finished = it.work / "Finished.logicx"
    original_routes = {}
    before = saved_rows(data(finished), routes=original_routes)
    anchor = next(r["channel"] for r in reversed(before) if r["channel"] and r["depth"] == 0)
    # Each new track is inserted immediately after the same anchor, in reverse group order.
    names = ["Pad_51.wav", "Guitar_53.wav", "Bass_52.wav"]
    added = edit(it, finished, "Added", [dict(field="track_create", value="audio", after=anchor, name=n)
                                         for n in names])
    with project(it, added, "incremental"):
        it.call("system.refresh_cache")
        plan, refused = it.call("project.organize_plan", dict(capture_current=True, detail="changes"))
        require(not refused and plan.get("summary", {}).get("changed") == 3
                and sorted(r["name"] for r in plan["tracks"]) == sorted(names), "expected three changed rows")
        refs = {r["track_ref"] for r in plan["tracks"]}
        require(plan["steps"] and all(s.get("target_ref") in refs for s in plan["steps"]), "old targets included")
        params = dict(plan["apply"])
        params.pop("command")
        reply, refused = apply_names(it, params)
        routes = {}
        saved = saved_rows(data(it.copy), routes=routes)
        original = {r["uuid"] for r in before}
        require(all(routes.get(uid) == original_routes[uid] for uid in original), "old routing changed")
        require(not refused and [r for r in saved if r["uuid"] in original] == before
                and sorted(r["name"] for r in saved if r["uuid"] not in original) ==
                sorted(n[:-4].replace("_", " ") for n in names), "saved rows differ")
        results["incremental"] = True


def explicit_name(it, source, size, results):
    channel = saved_rows(data(source))[0]["channel"]
    source = edit(it, source, "Override", [dict(field="track_name", channel=channel, value="Audio 14")])
    with project(it, source, "explicit"):
        before = it.read_tracks()
        index = before.index("Audio 14")
        report = inspect(it, before)
        ref = next(r["track_ref"] for r in report["tracks"]["rows"] if r["track_index"] == index)
        plan, refused = it.call("project.organize_plan", dict(snapshot_id=report["snapshot_id"],
            steps=["color"], overrides=[dict(target_ref=ref, name="Lead Vox")]))
        require(not refused and plan.get("apply"), "missing color-only override plan")
        params = dict(plan["apply"])
        params.pop("command")
        reply, refused = apply_names(it, params)
        before[index] = "Lead Vox"
        rows = saved_rows(data(it.copy))
        require(not refused and it.read_tracks() == before and [r["name"] for r in rows] == before
                and rows[index]["color"] == 73, "wrong saved vocal name, color or peers")
        results["explicit-name"] = True


def one_call(it, source, size, results):
    def preview(current):
        with project(it, source, "current" if current else "snapshot"):
            it.call("system.refresh_cache")
            before = it.read_tracks()
            selected = it.read_tracks_selected()
            digest = hashlib.sha256(data(it.copy)).digest()
            require(len(before) == size, "incomplete flat rail")
            args = dict(capture_current=True) if current else dict(snapshot_id=inspect(it, before)["snapshot_id"])
            plan, refused = it.call("project.organize_plan", args)
            require(not refused and plan.get("steps") and plan.get("snapshot_id"), "preview unavailable")
            require(it.read_tracks() == before and it.read_tracks_selected() == selected
                    and hashlib.sha256(data(it.copy)).digest() == digest, "rail, selection or file changed")
            refs = {r["track_ref"]: r["track_index"] for r in plan["tracks"]}
            def normalize(value):
                if isinstance(value, dict):
                    return {k: normalize(v) for k, v in value.items()}
                if isinstance(value, list):
                    return [normalize(v) for v in value]
                return refs.get(value, value)
            return normalize(plan["steps"])
    require(preview(True) == preview(False), "one-call steps differ")
    results["capture-current"] = True


@contextmanager
def second_server(it, point):
    out = it.out / ("writer-" + point)
    out.mkdir()
    writer = Live(it.binary, out, False)
    writer.copy, writer.pinned_document = it.copy, it.pinned_document
    try:
        writer.start()
        yield writer
    finally:
        try:
            stop_server(writer)
        finally:
            writer.record.close()


def intervening_rename(it, index, before):
    # The approving server must not see a mutation request. Read both effects
    # on the original rail, independently of what the second server reports.
    require(before[index] != "Manual", "rename would be a no-op")
    expected = list(before)
    expected[index] = "Manual"
    with second_server(it, "changed-project") as writer:
        owned(it)
        require(it.read_tracks() == before, "rail changed before selection")
        writer.call("tracks.select", dict(index=index))
        require(wait_for(it.read_tracks_selected, lambda selected: selected == [index], 3) == [index],
                "could not select rename target")
        owned(it)
        require(it.read_tracks() == before and it.read_tracks_selected() == [index], "rename target moved")
        writer.call("tracks.rename", dict(index=index, name="Manual"))
        require(wait_for(it.read_tracks, lambda names: names == expected, 3) == expected, "intervening rename failed")
        return expected


def retention(it, results, point):
    source = edit(it, it.seed, "Retention", fixture_edits(saved_rows(data(it.seed)), 30))
    with project(it, source, point):
        before = it.read_tracks()
        rows = saved_rows(data(it.copy))
        require(len(before) == len(rows) == 30, "missing rows")
        report = inspect(it, before)
        target = next(r for r in report["tracks"]["rows"] if r.get("track_ref")
                      and rows[r["track_index"]]["channel"].startswith("Audio "))
        index = target["track_index"]
        plan, refused = it.call("project.organize_plan", dict(snapshot_id=report["snapshot_id"],
            steps=["name"], overrides=[dict(target_ref=r["track_ref"],
                name="Approved" if r["track_index"] == index else before[r["track_index"]])
                for r in report["tracks"]["rows"] if r.get("track_ref")]))
        require(not refused and plan.get("executable"), "no approved name plan")
        params = dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True, idempotency_key=point)
        if point == "retention":
            time.sleep(540)
        else:
            before = intervening_rename(it, index, before)
        reply, refused = apply_names(it, params)
        if point == "retention":
            before[index] = "Approved"
            require(not refused and reply.get("saga_state") == "completed"
                    and it.read_tracks() == before, "nine-minute plan failed")
        else:
            require(refused and reply.get("write_attempted") is False and it.read_tracks() == before
                    and saved_rows(data(it.copy)) == rows, "stale plan wrote or did not refuse")
        results[point] = True


CLEAR = {("EMAG", 213): "keys", ("EMAG", 216): "keys", ("EMAG", 223): "keys", ("EMAG", 238): "drums",
         ("EMAG", 281): "drums", ("CLEM", "ANML", 0): "drums", ("CLEM", "InWr", 5): "bass", ("CLEM", "InWr", 4): "keys",
         ("CLEM", "InWr", 3): "orchestral", ("CLEM", "InWr", 2): "orchestral"}


TEMPLATES = {
    "03 Songwriter.logicx": {("CLEM", "ANML", 0), ("CLEM", "InWr", 4)},
    "04 Step Sequencer.logicx": {("EMAG", 238), ("EMAG", 281)},
    "Neon Dreams.logicx": {("EMAG", 213)},
}


def save_template(it):
    # Instruments may finish loading and dirty the upgraded copy after Save.
    for attempt in range(3):
        dirty = document(it)  # Recheck the sole document's path before each save.
        it.osa(f"save (first document whose path is {json.dumps(str(it.copy))})")
        if wait_for(lambda: document(it), lambda value: not value, 10) is False:
            identity, _ = snapshot(it.copy)
            time.sleep(.5)
            if not document(it) and snapshot(it.copy)[0] == identity:
                return
        it.note(template=it.copy.name, save_attempt=attempt+1, dirty_before=dirty,
                dirty_after=document(it), overlays=[it.overlay_text(e) for e in it.overlays()])
    raise RuntimeError("save did not settle after three attempts")


def saved_template(it, source):
    require(it.read_document_count() == 0, "close other documents first")
    it.copy = it.work / ("Instrument-" + source.name)
    it.pinned_document, it.held = str(it.copy), None
    shutil.copytree(source, it.copy)
    try:
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        save_template(it)
    finally:
        if it.read_document_count():
            it.close_own()
    require(it.read_document_count() == 0, "template still open")
    return it.copy


def instruments(it, results, folder):
    """Compare the closed, upgraded copies with the independent instrument slots."""
    seen, failures = set(), []
    for name, required in TEMPLATES.items():
        try:
            template, = [p for p in folder.rglob(name) if p.is_dir()]
            source = saved_template(it, template)
            blob = data(source)
            rows = saved_rows(blob)
        except Exception as exc:
            it.note(unread=name, reason=str(exc))
            failures.append((name, str(exc)))
            continue
        strips, slots, pos = {}, {}, 24
        while pos < len(blob):
            tag, owner = blob[pos:pos+4], int.from_bytes(blob[pos+14:pos+16], "little")
            end = pos + 36 + int.from_bytes(blob[pos+28:pos+32], "little")
            p = blob[pos+36:end]
            if tag == b"OCuA" and len(p) > 200 and blob[pos+18:pos+20] == bytes([255, 255]):
                strips[p[-48:-32].hex()] = owner
            if tag == b"UCuA" and len(p) > 151 and p[4:6] == bytes([1, 0]) and p[151] & 8:
                maker = p[132:136][::-1].decode("latin1")
                slots.setdefault(owner, []).append((maker, int.from_bytes(p[140:144], "little")) if maker == "EMAG" else
                    (maker, p[140:144][::-1].decode("latin1"), int.from_bytes(p[136:140], "little")))
            pos = end
        found = {code for codes in slots.values() for code in codes if code in CLEAR}
        seen.update(found)
        it.note(template=name, codes=sorted(found))
        if required - found:
            failures.append((name, "missing slots", sorted(required - found)))
        try:
            preview, refused = it.call("project.organize_plan", dict(path=str(source)))
            require(data(source) == blob, "the preview wrote")
            require(not refused, preview.get("error", "preview refused"))
            observed = {r["channel"]: r for r in preview["tracks"]}
        except Exception as exc:
            failures.append((name, str(exc)))
            continue
        verified, inside = set(), set()
        for row in rows:
            codes, track = slots.get(strips.get(row["uuid"]), []), observed.get(row["channel"])
            if not any(code in CLEAR for code in codes):
                continue
            if track and track.get("left_alone") == "existing_stack_member":
                inside.update(codes)  # a stack that is there is kept with everything in it, so its members are not judged
                continue
            if track is None or len(codes) != 1:
                failures.append((name, row["name"], "missing track or ambiguous slot", codes))
                continue
            component = track.get("instrument_component") or {}
            said = [e["group"] for e in track.get("evidence") or [] if e["signal"] == "instrument"]
            code = tuple(v for v in (component.get("manufacturer"), component.get("code"), component.get("variant")) if v is not None)
            it.note(project=source.name, row=row["name"], saved=codes[0], component=component, said=said)
            if code != tuple(str(v) if codes[0][0] == "EMAG" else v for v in codes[0]) or said != [CLEAR[codes[0]]]:
                failures.append((source.name, row["name"], codes[0], component, said))
            else:
                verified.add(codes[0])
        if found - verified - inside:
            failures.append((name, "unverified", sorted(found - verified)))
    it.note(seen=sorted(seen), missing=sorted(CLEAR.keys() - seen), failures=failures)
    print("Instrument codes seen", sorted(seen), "absent", sorted(CLEAR.keys() - seen))
    results["instruments"] = failures[:4] or True


def apply_chain(it, request):
    params = dict(request)
    require(params.pop("command") == "apply_session_repair" and params["confirmed"], "partial preview")
    while True:
        stopped(it)
        reply, refused = apply_names(it, params)
        if not (refused and reply.get("safe_to_retry") and reply.get("run") == "in_progress"):
            break
        require(reply.get("idempotency_key") == params["idempotency_key"], "foreign checkpoint")
    require(not refused and reply.get("verified") and not document(it), str(reply.get("error")))


def chain(it, results, mixed=None):
    base = edit(it, it.seed, "Thirty", fixture_edits(saved_rows(data(it.seed)), 30))
    flat = live_fixture(it, base, 30)
    channels = [r["channel"] for r in saved_rows(data(flat))]
    for point in ("10-stacks", "15-groups"):
        try:
            custom = point == "15-groups"
            if custom:
                # The first row is the anchor of a temporary-folder pass.
                source = edit(it, flat, "DrumsFirst", [dict(field="track_sort", channel=channels[1], before=channels[0])])
            elif mixed:
                source = mixed
            else:
                # The summing main track supplies a routed Aux row alongside the old folder.
                source = edit(it, flat, "Mixed", [
                    dict(field="track_delete", channel=channels[-5]),
                    dict(field="track_delete", channel=channels[-6]),
                    dict(field="track_stack", value="Old Folder", members=channels[-4:-2]),
                    dict(field="track_stack", value="Return", members=channels[-2:], stack="summing"),
                    dict(field="track_name", channel=channels[6], value="Take 907")])
            with project(it, source, point):
                routes = {}
                rows = saved_rows(data(it.copy), routes=routes)
                visible = it.read_tracks()
                report = inspect(it, visible)
                args = dict(snapshot_id=report["snapshot_id"])
                keep = []
                if custom:
                    args.update(group_order=["drums", "vocals"], group_colors=dict(drums=45, vocals=11))
                else:
                    require(len(rows) == 30 and any(r["channel"].startswith("Aux ") for r in rows)
                            and any(r["channel"].startswith("Sub ") for r in rows), "missing Aux or folder")
                    excluded = next(r for r in rows[2:] if not r["depth"] and r["channel"].startswith("Audio "))
                    index = visible.index(excluded["name"])
                    args["exclude"] = [next(r["track_ref"] for r in report["tracks"]["rows"] if r["track_index"] == index)]
                    keep = [r for r in rows if r["depth"] or not r["channel"].startswith("Audio ")
                            or r == excluded or r["name"] == "Take 907"]
                plan, refused = it.call("project.organize_plan", args)
                require(not refused and plan.get("apply") and not plan.get("copy_only"),
                        str(plan.get("live_blocked") or plan.get("copy_only") or plan.get("hint")))
                stacks = [s for s in plan["steps"] if s["kind"] == "stack"]
                require({s["name"] for s in stacks} == {"Drums", "Vocals"}, "missing new stacks")
                apply_chain(it, plan["apply"])
                after_routes = {}
                after = saved_rows(data(it.copy), routes=after_routes)
                landed = {r["uuid"]: r for r in after}
                if not custom:
                    changed = [r["name"] for r in keep if landed.get(r["uuid"]) != r
                               or after_routes.get(r["uuid"]) != routes[r["uuid"]]]
                    results["14-preserved"] = changed or True
                refs = {r["track_ref"]: visible[r["track_index"]] for r in report["tracks"]["rows"]}
                for stack in stacks:
                    start = next(i for i, r in enumerate(after) if r["name"] == stack["name"] and not r["depth"])
                    end = next((i for i in range(start+1, len(after)) if not after[i]["depth"]), len(after))
                    expected = [next(r["uuid"] for r in rows if r["name"] == refs[ref]) for ref in stack["members"]]
                    require([r["uuid"] for r in after[start+1:end]] == expected, "wrong members " + stack["name"])
                if custom:
                    require(after[0]["name"] == "Drums" and len(rows) == 30 and all(
                        landed[r["uuid"]]["color"] == (45 if r["name"].startswith("Snare") else 11)
                        and landed[r["uuid"]]["depth"] == 1 for r in rows), "wrong order, colors or depths")
                results[point] = True
        except TimeoutError:
            raise
        except Exception as exc:
            results[point] = diagnostic(exc)
            if not custom:
                results.setdefault("14-preserved", diagnostic(exc))


STOPS = ("cancel-colors", "cancel-folder", "folded", "reordered", "swap", "same-name", "cancel-swap")


def stop_plan(it, point, rows, *, empty=False):
    rail = it.read_tracks()
    report = inspect(it, rail)
    refs = {r["track_ref"]: r["name"] for r in report["tracks"]["rows"] if r.get("track_ref")}
    require([name for name in refs.values() if name in rail] == rail, "unexpected inspected rail")
    keep = {r["name"] for r in rows if r["channel"].startswith("Inst ")}
    args = dict(snapshot_id=report["snapshot_id"], exclude=[ref for ref, name in refs.items() if name in keep])
    if point in ("cancel-colors", "cancel-folder"):
        args.update(steps=["color", "stack"])
    else:
        names = [r["name"] for r in rows]
        if point.endswith("swap"):
            # After completion the same UUIDs already have the requested names.
            goals = dict(zip(names[:2], names[:2] if empty else names[1::-1]))
        else:
            goals = {names[0]: "Approved"}
        args.update(steps=["name"], overrides=[dict(target_ref=ref, name=goals[name])
                                               for ref, name in refs.items() if name in goals])
    full, refused = it.call("project.organize_plan", args)
    if empty:
        require(not refused and full.get("steps") == [] and not full.get("apply"), "work remains after completion")
        return
    plan = full.get("live_plan", full)
    require(not refused and not full.get("copy_only") and plan.get("executable") and plan.get("steps")
            and it.read_tracks() == rail, f"{point} plan unavailable {full.get('hint')}")
    params = dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True,
                  idempotency_key="stops-" + plan["plan_id"])
    return params, plan["steps"], refs


def stop_effects(steps, refs):
    effects = []
    for s in steps:
        if s["kind"] == "color":
            effects.append(("color", tuple(sorted((refs[c["target_ref"]], c["before"]["color"], c["after"]["color"])
                                                  for c in s["colors"]))))
        elif s["kind"] == "stack" and s["stack"] == "folder":
            effects.append(("stack", s["name"], tuple(refs[r] for r in s["members"])))
        else:
            require(s["kind"] == "name" and s["before"]["name"] == refs[s["target_ref"]], "unexpected step")
            effects.append(("name", s["before"]["name"], s["after"]["name"]))
    return effects


def check_stop_rows(rows, effects, saved, rail):
    # Compare by original UUID and position. Never look up a renamed track by its new name.
    expected = [dict(r) for r in rows]
    originals = {r["name"]: copy for r, copy in zip(rows, expected)}
    for kind, target, *values in effects:
        if kind == "color":
            for name, old, new in target:
                require(originals[name]["color"] == old, "wrong starting color")
                originals[name]["color"] = new
        elif kind == "name":
            originals[target]["name"] = values[0]
        else:
            members = [originals[n] for n in values[0]]
            i = expected.index(members[0])
            require(expected[i:i+len(members)] == members and saved[i]["name"] == target
                    and not saved[i]["depth"] and saved[i]["channel"].startswith("Sub "), "wrong folder")
            expected.insert(i, saved[i])
            for member in members:
                member["depth"] = 1
    require(saved == expected and len({r["uuid"] for r in saved}) == len(saved), "saved rows differ from receipt")
    visible = []
    for i, row in enumerate(saved):
        if not row["depth"] or not saved[i-1]["depth"]:
            show = not row["depth"] or row["name"] in rail
        if show:
            visible.append(row["name"])
    require(rail == visible, f"rail {rail} expected {visible}")


def cancel_at(it, params, observed):
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    try:
        while it.lines.empty() and time.monotonic() - start < 80:
            if observed():
                key = params["idempotency_key"]
                ack, refused = it.call("system.saga_cancel", dict(idempotency_key=key))
                require(not refused and ack.get("status") == "cancellation_requested"
                        and ack.get("idempotency_key") == key, f"cancel {ack}")
                break
            time.sleep(.01)
        else:
            raise RuntimeError("missed cancellation boundary")
    finally:
        answer = it.receive(request, limit=150)["result"]
        result = it.record_reply("project.apply_session_repair", params, front, start, answer)
    return result


def stop_selection(it, steps):
    indices = it.read_tracks_selected()
    if any(s["kind"] == "name" for s in steps):
        return indices
    # A new folder can take the original selection's index.
    rail = it.read_tracks()
    return [rail[i] for i in indices]


def stop_answer(it, reply, steps, selected, disposition):
    finished = disposition == "completed_verified"
    stale = disposition == "refused_before_write"
    view = reply.get("view", {})
    after = stop_selection(it, steps)
    selection = ("restored", "unchanged") if selected == after else ("changed",)
    mixer = ("unchanged", "restored") if it.read_mixer_visible() else ("changed",)
    require(reply.get("run") == ("finished" if finished else "stopped") and reply.get("safe_to_retry") is False
            and reply.get("next_action") == ("none" if finished else "inspect_and_plan_again")
            and reply.get("final_disposition") == disposition
            and view.get("selection") in selection + (("unread",) if stale else ())
            and view.get("mixer_visible") in mixer + (("unread",) if stale else ()),
            f"wrong answer {reply.get('final_disposition')} {view} selection {selected} -> {after}")
    statuses = reply.get("step_status", [])
    if stale:
        require(reply.get("write_attempted") is False, "stale plan attempted a write")
        if statuses:
            receipt(steps, statuses, ["not_run"] * len(steps))
    elif finished:
        require(reply.get("verified") is True, "unverified completion")
        receipt(steps, statuses, ["done"] * len(steps))


def stop_run(it, point, rows, writer):
    swap = point.endswith("swap")
    names = [r["name"] for r in rows]
    goals = ([("name", names[0], names[1]), ("name", names[1], names[0])] if swap else [
        ("color", tuple(sorted((name, 81, 73) for name in names[:3]))),
        ("stack", "Vocals", tuple(names[:5])), ("stack", "Drums", tuple(names[5:10]))])
    params, steps, refs = stop_plan(it, point, rows)
    effects = stop_effects(steps, refs)
    require(effects == goals, f"unexpected plan {effects}")
    if point != "swap":
        colored = [dict(r, color=73) if i < 3 else r for i, r in enumerate(rows)]
        if swap:
            fields = [next(c for c in it.ax.children(h) if it.get(c, "AXRole") == "AXTextField")
                      for h in it.headers()[:2]]

        def observed():
            if swap:
                return [it.get(f, "AXDescription") for f in fields] == [names[1], names[1]]
            if point == "cancel-colors":
                try:
                    return saved_rows(data(it.copy)) == colored
                except (FileNotFoundError, ValueError, RuntimeError):
                    return False
            try:
                current = it.read_tracks()
            except StopIteration:  # LB-227, the rail is redrawn during a stack.
                return False
            return "Vocals" in current and "Drums" not in current
        selected = stop_selection(it, steps)
        stopped(it)
        reply, _ = cancel_at(it, params, observed)
        require(reply.get("digest") == params["digest"] and reply.get("idempotency_key") == params["idempotency_key"],
                "foreign cancellation")
        statuses = reply["step_status"]
        states = [s["status"] for s in statuses]
        receipt(steps, statuses, states)
        count = sum(s in ("recovered", "residual") for s in states)
        boundary = 2 if point == "cancel-folder" else 1
        require(boundary <= count <= boundary+1 and all(s in ("recovered", "residual") for s in states[:count])
                and all(s == "not_run" for s in states[count:]), f"wrong cancellation prefix {states}")
        left = [e for e, state in zip(effects, states) if state == "residual"]
        stop_answer(it, reply, steps, selected, "stopped_with_residuals" if left else "stopped_fully_compensated")
        require(not swap or not left, "swap was not undone")
        owned(writer)
        rail = it.read_tracks()
        if not left:
            check_stop_rows(rows, [], saved_rows(data(it.copy)), rail)
        if document(it):
            writer.save_rail(force=True)
        require(rail == it.read_tracks(), "rail changed while saving")
        saved = saved_rows(data(it.copy))
        it.note(stopped_rows=saved, residual=left, rail=it.read_tracks())
        check_stop_rows(rows, left, saved, it.read_tracks())
        remaining = [e for e in goals if e not in left]
        if not remaining:
            return stop_plan(it, point, saved, empty=True)
        params, steps, refs = stop_plan(it, point, saved)
        require(stop_effects(steps, refs) == remaining, "new plan differs from remaining work")
    selected = stop_selection(it, steps)
    stopped(it)
    reply, refused = apply_names(it, params)
    require(not refused and reply.get("digest") == params["digest"]
            and reply.get("idempotency_key") == params["idempotency_key"], f"completion refused {reply.get('error')}")
    stop_answer(it, reply, steps, selected, "completed_verified")
    owned(writer)
    if swap:
        require(it.read_tracks() == names[1::-1] + names[2:], "swap did not reach the rail")
        writer.save_rail(force=True)
    require(not document(it), "unsaved final changes")
    final = saved_rows(data(it.copy))
    it.note(final_rows=final, rail=it.read_tracks())
    check_stop_rows(rows, goals, final, it.read_tracks())
    stop_plan(it, point, final, empty=True)


def stale_run(it, writer, point, rows):
    from probe_969 import disclose
    names = [r["name"] for r in rows]
    owned(writer)
    if point == "folded":
        writer.call("tracks.stack", dict(action="create", kind="folder", indices=[8, 9], name="Old Folder"))
        folded = names[:8] + ["Old Folder"] + names[10:]
        if it.read_tracks() == folded:
            disclose(writer, 8, "Old Folder")
        names.insert(8, "Old Folder")
        require(wait_for(it.read_tracks, lambda x: x == names, 4) == names, "old folder not open")
        writer.save_rail(force=True)
        rows = saved_rows(data(it.copy))
        require([r["name"] for r in rows] == names and [r["depth"] for r in rows] == [0]*9+[1, 1, 0, 0],
                "old folder membership")
    params, steps, refs = stop_plan(it, point, rows)
    require(stop_effects(steps, refs) == [("name", names[0], "Approved")], "wrong stale target")
    selected = stop_selection(it, steps)
    original = it.copy
    owned(writer)
    if point == "folded":
        # No fold command. Use the second client's Mixer switch, as in the stack probe.
        disclose(writer, 8, "Old Folder")
        names = folded
    elif point == "reordered":
        writer.call("tracks.stack", dict(action="move", indices=[2], after_index=0, confirmed=True))
        names[1], names[2] = names[2], names[1]
        rows = rows.copy()
        rows[1], rows[2] = rows[2], rows[1]
    else:
        other = it.work / "Other" / original.name
        shutil.copytree(original, other)
        it.restore_mixer()
        writer.call("project.close", dict(path=str(original), saving="no", confirmed=True))
        require(it.read_document_count() == 0, "original did not close")
        for client in (it, writer):
            client.copy, client.pinned_document, client.held = other, str(other), None
        writer.call("project.open", dict(path=str(other), confirmed=True))
        it.ready()
        window = owned(it)
        if it.get(it.app(), "AXMainWindow") != window:
            writer.ax.perform(writer.window(), "AXRaise")
            require(wait_for(lambda: it.get(it.app(), "AXMainWindow") == window, bool, 3), "namesake not in front")
    require(wait_for(it.read_tracks, lambda x: x == names, 4) == names, "manual change not observed")
    stopped(it)
    if point == "reordered":
        writer.save_rail(force=True)
    prior = snapshot(original)[0]
    current = snapshot(it.copy)[0]
    dirty = document(it)
    require(saved_rows(data(it.copy)) == rows and it.read_tracks() == names, "unexpected saved change")
    it.note(manual_rail=names, saved=rows, hashes=[prior[-1], current[-1]])
    reply, refused = apply_names(it, params)
    owned(it)
    require(refused and it.read_tracks() == names and document(it) == dirty
            and snapshot(original)[0] == prior and snapshot(it.copy)[0] == current, "stale plan wrote or did not refuse")
    stop_answer(it, reply, steps, selected, "refused_before_write")
    with it.mixer_for_read():
        _, fresh, refs = stop_plan(it, point, rows)
        require(stop_effects(fresh, refs) == [("name", names[0], "Approved")], "stale replan differs")


def stops(it, results):
    # Leave both instrument tracks and their region intact. No setup opening.
    base = edit(it, it.seed, "Twelve", fixture_edits(saved_rows(data(it.seed)), 12))
    edits = []
    for i, row in enumerate(saved_rows(data(base))[:10]):
        require(row["channel"].startswith("Audio "), "expected ten audio tracks first")
        stem, color = ("Lead Vox", 73) if i < 5 else ("Snare", 77)
        edits.extend([dict(field="track_name", channel=row["channel"], value=f"{stem} {i+1:02d}"),
                      dict(field="track_color", channel=row["channel"], value=81 if i < 3 else color)])
    source = edit(it, base, "Stops", edits)
    rows = saved_rows(data(source))
    require(len(rows) == 12, "expected twelve tracks")
    for point in STOPS:
        if point == "same-name":
            continue  # Share the swap opening, then open its namesake once.
        try:
            with project(it, source, point), second_server(it, point) as writer:
                require(it.read_tracks() == [r["name"] for r in rows], "unexpected initial rail")
                if point in ("folded", "reordered"):
                    stale_run(it, writer, point, rows)
                elif point == "swap":
                    try:
                        stop_run(it, point, rows, writer)
                        results[point] = True
                    except TimeoutError:
                        raise
                    except Exception as exc:
                        results[point] = diagnostic(exc)
                    point = "same-name"
                    owned(writer)
                    writer.save_rail()
                    stale_run(it, writer, point, saved_rows(data(it.copy)))
                else:
                    stop_run(it, point, rows, writer)
                results[point] = True
        except TimeoutError:
            raise
        except Exception as exc:
            results[point] = diagnostic(exc)


# One name per group in Japanese, Korean, Simplified and Traditional Chinese.
WORDS = dict(vocals=("ボーカル", "보컬", "人声", "人聲"), drums=("ドラム", "드럼", "军鼓", "軍鼓"),
             bass=("ベース", "베이스", "贝斯", "貝斯"), guitars=("ギター", "통기타", "吉他", "木吉他"),
             keys=("ピアノ", "피아노", "钢琴", "鋼琴"), orchestral=("バイオリン", "바이올린", "弦乐", "弦樂"),
             synths=("シンセ", "신스", "合成器", "音墊"), fx=("効果音", "효과음", "音效", "特效"))


def words(it, results):
    """Each name in the open project decides its group, and the answer says so."""
    expected = {f"{name} {i+1}": group for group, names in WORDS.items() for i, name in enumerate(names)}
    anchor = next(r["channel"] for r in saved_rows(data(it.seed)) if r["channel"].startswith("Audio "))
    source = edit(it, it.seed, "Words", [dict(field="track_create", value="audio", after=anchor, name=name)
                                         for name in expected])
    with project(it, source, "words"):
        require(expected.keys() <= set(it.read_tracks()), "Logic does not show the names")
        plan, refused = it.call("project.organize_plan", dict(capture_current=True))
        require(not refused, plan.get("error"))
        said = {r["name"]: (r["group"], [(e["signal"], e["value"], e["group"]) for e in r["evidence"]]) for r in plan["tracks"]}
    wrong = {n: said.get(n) for n, g in expected.items() if said.get(n) != (g, [("name_keyword", n, g)])}
    print(f"{len(expected) - len(wrong)} of {len(expected)} names in their group, tracks read {len(said)}")
    require(not wrong, wrong)
    results["words"] = True


def main(size):
    if "--stops" in sys.argv:
        sys.argv.remove("--stops")
        return run(STOPS, stops, timeout_seconds=460)
    if "--chain" in sys.argv:
        sys.argv.remove("--chain")
        mixed = None
        if "--mixed" in sys.argv:
            index = sys.argv.index("--mixed")
            mixed = Path(sys.argv.pop(index + 1)).resolve()
            sys.argv.pop(index)
        return run(["10-stacks", "14-preserved", "15-groups"], lambda it, results: chain(it, results, mixed),
                   timeout_seconds=580)
    if "--words" in sys.argv:
        sys.argv.remove("--words")
        return run(["words"], words)
    if "--instruments" in sys.argv:
        index = sys.argv.index("--instruments")
        fixture = Path(sys.argv.pop(index + 1)).resolve()
        sys.argv.pop(index)
        return run(["instruments"], lambda it, results: instruments(it, results, fixture))
    for point in ("retention", "changed-project"):
        if "--" + point in sys.argv:
            sys.argv.remove("--" + point)
            return run([point], lambda it, results: retention(it, results, point), timeout_seconds=600)
    return run([f"{size}-{p}" for p in (ALL + (EXTRA if size == 30 else ()))], lambda it, results: measure(it, results, size),
               description=__doc__, timeout_seconds=1100 if size == 60 else 530)


if __name__ == "__main__":
    raise SystemExit(main(30))
