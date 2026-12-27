#!/usr/bin/env python3
"""Run under LIVE.lock as for probe_299, on the fixture's first Channel EQ."""
import hashlib
import json
import re
import time
from pathlib import Path

from probe_299 import apply, call, holds, independent, insert_ref, require, run, snapshot, start_surface, trace, unchanged, undo
from recipe_runner import tone


points = ["snapshot", "invalid-later-row", "all-bands", "diff", "reset", "undo-reset",
          "undo-plan", "external-edit", "advice", "key-conflict", "undo-advice", "cancel-after-write", "restart"]


def cancel_partial(it, ref, changes, before, after):
    mark = len(trace(it))
    request = it.submit("tools/call", {"name": "logic_plugins", "arguments": {
        "command": "apply_parameters_verified", "params": dict(target_ref=ref, changes=changes,
                                                              confirmed=True, idempotency_key="interrupt")}})
    end = time.monotonic() + 30
    while time.monotonic() < end:
        events = trace(it)[mark:]
        first = next((i for i, line in enumerate(events) if " T /3/par9 " in line), None)
        if first is not None and any(" R /3/value9 " in line and line.split(" R /3/value9 ")[1].strip().startswith("40")
                                     for line in events[first+1:]):
            it.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                                              "params": {"requestId": request, "reason": "probe"}}) + "\n")
            it.server.stdin.flush()
            it.note(cancel_sent=request, monotonic_ns=time.monotonic_ns(), trigger=events[first:])
            reply = it.receive(request)
            sent = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
            it.note(cancelled=reply, writes_at_reply=sent)
            text = (reply.get("result", {}).get("content") or [{}])[0].get("text", "{}")
            result = json.loads(text)
            entries = result.get("entries", [])
            cancelled = reply.get("id") == request and (
                reply.get("error", {}).get("code") == -32800
                or (result.get("state") == "C" and result.get("idempotency_key") == "interrupt"
                    and result.get("write_attempted") is True and result.get("written_count") == 1
                    and len(entries) == len(changes) > 1 and entries[0].get("param") == "LoCutFrq"
                    and entries[0].get("write_attempted") is True
                    and all(e.get("write_attempted") is False for e in entries[1:])
                    and result.get("restoration", {}).get("outcome") == "fully_restored"))
            require(cancelled, ("missing cancellation result", request, result.get("state"),
                                result.get("hint"), "writes", len(sent), sent[:2]))
            # A reply can precede shielded cleanup. Wait for the inverse, then verify by a fresh page walk.
            while time.monotonic() < end:
                writes = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
                if len(writes) >= 2:
                    time.sleep(4)
                    writes = [line.split()[2:] for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
                    require(len(writes) == 2 and all(addr == "/3/par9" and abs(float(raw) - value) < 1e-6
                            for (addr, raw), value in zip(writes, (after["LoCutFrq"][0], before["LoCutFrq"][0]))), writes)
                    return mark
                time.sleep(.05)
            break
        time.sleep(.005)
    raise RuntimeError("no forward write and inverse observed")


def reset_reference(it):
    # A freshly inserted second EQ on another track supplies the independent reset reference.
    other = 1
    inserts = it.read_strip(other, "inserts")
    it.note(reset_reference_track=it.names["track1"], ax_inserts=inserts)
    inventory = call(it, "plugins.get_inventory", track=other)
    slots = inventory["plugins"]
    require(inventory.get("complete") and [name for name, _ in inserts] == ["Gain"]
            and len(slots) >= 2 and slots[0]["insert"] == 0 and slots[0]["name"] == "Gain"
            and slots[0]["read_status"] == "ok" and slots[1]["insert"] == 1
            and all(s["read_status"] == "empty" for s in slots[1:]), ("reset reference strip", inserts, slots))
    call(it, "plugins.insert_verified", track=other, insert=1, plugin="Channel EQ", expected_name=it.names["track1"],
         mode="duplicate_applyback", project_expected_path=str(it.copy))
    observed = it.read_strip(other, "inserts")
    require(sorted(name for name, _ in observed) == ["Channel EQ", "Gain"], ("after insertion", observed))
    new = call(it, "plugins.get_inventory", track=other)["plugins"][1]["plugin_insert_ref"]
    return snapshot(it, new, 41, track=other)


def restart_feedback(it):
    """LB-52. A retained socket can stay silent when the new server asks for the same page."""
    traffic = trace(it)
    it.note(restart_page_requests=sum(line.split()[1:] == ["T", "/3"] for line in traffic),
            restart_received=sum(" R " in line for line in traffic), restart_window=it.window_evidence())
    if any(" R /3/track# " in line for line in traffic):
        return
    require(any(" T /3 " in line for line in traffic), "no page 3 request after restart")
    window = it.window()
    area, = it.project_mixers(window)
    names = it.read_tracks()
    original, = it.read_tracks_selected()
    require(original in (0, 1) and all(names[i] == it.names[f"track{i}"] and names.count(names[i]) == 1
                                       for i in (0, 1)), ("expected fixture audio tracks", original, names))

    def strip(index):
        require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy
                and it.get(it.pane("play"), "AXValue") == 0 and it.window() == window
                and list(it.project_mixers(window)) == [area] and it.read_tracks() == names,
                "lost stopped fixture or Mixer during restart")
        candidate, = [e for name, e in it.named_strips(area) if name == names[index]]
        return candidate

    def select(index):
        candidate = strip(index)
        mark = len(trace(it))
        require(it.ax.set(area, "AXSelectedChildren", [candidate]) == 0, ("Mixer selection failed", index))
        deadline = time.monotonic() + 3
        while True:
            time.sleep(.1)
            selected = it.read_tracks_selected()
            held = list(it.get(area, "AXSelectedChildren") or []) == [strip(index)]
            echoes = [line for line in trace(it)[mark:] if " R /3/track" in line]
            fields = dict(line.split(" R ", 1)[1].split(" ", 1) for line in echoes)
            ready = (selected == [index] and held and fields.get("/3/track#") == str(index + 1)
                     and fields.get("/3/trackname") == names[index])
            if ready or time.monotonic() >= deadline:
                it.note(restart_selection=index, headers=selected, mixer_matches=held, track_echoes=echoes)
                require(ready, ("restart track feedback", index, selected, held, echoes))
                return

    require(list(it.get(area, "AXSelectedChildren") or []) == [strip(original)], "Mixer and header disagree")
    try:
        select(1 - original)
    finally:
        if it.read_tracks_selected() == [1 - original]:
            select(original)
    require(it.read_tracks_selected() == [original], "original track not restored")


def measure(it, check):
    # Inserting a plug-in can retire existing bindings. Finish fixture changes
    # before acquiring the one reference used through plan, reset and both undos.
    defaults = None
    with independent(it, "reset", "undo-reset"):
        defaults = reset_reference(it)
    ref = insert_ref(it, 0)
    before = snapshot(it, ref, 41)
    check("snapshot", "MastGain" in before and "Peak4Frq" in before, before)
    baseline = call(it, "plugins.get_parameters_verified", target_ref=ref)["parameters"]
    require({r["param"]: (r["control"], r["display"]) for r in baseline} == before, "starting EQ changed")

    def refused(key, changes, **extras):
        answers = []
        silent = unchanged(it, lambda: answers.append(it.call("plugins.apply_parameters_verified",
            dict(target_ref=ref, idempotency_key=key, confirmed=True, changes=changes, **extras))))
        result, error = answers[0]
        require(silent and (error or result.get("state") == "C"), result)
        return result

    wanted = {"LoCutFrq": 40, "LoShGain": -2, "Peak1Gai": -3, "Peak2Gai": -4, "Peak3Gai": -5,
              "Peak4Gai": -6, "HiShGain": -1, "HiCutFrq": 16000, "LoCuOn/O": True, "HiCuOn/O": True}
    changes = [dict(param=k, value=v) for k, v in wanted.items()]
    with independent(it, "invalid-later-row"):
        refused("plan", changes + [dict(param="master_gain", value=300, unit="dB")])
        check("invalid-later-row", snapshot(it, ref, 41) == before, "invalid plan moved a control")
    if "invalid-later-row" in it.failures:
        require(snapshot(it, ref, 41) == before, "plan requires the original EQ")
    apply(it, ref, "plan", changes=changes)
    after = snapshot(it, ref, 41)
    check("all-bands", after != before and holds(before, after, wanted), after)
    with independent(it, "diff"):
        diff = call(it, "plugins.get_parameters_verified", target_ref=ref, compare_to=baseline)["comparison"]
        check("diff", {r["param"] for r in diff["changed"]} == {k for k in before if before[k] != after[k]}
              and not any(diff[k] for k in ("missing", "extra", "unknown")), diff)

    with independent(it, "reset", "undo-reset"):
        require(defaults is not None, "no independent reset reference")
        apply(it, ref, "reset", reset=True)
        with independent(it, "reset"):
            check("reset", snapshot(it, ref, 41) == defaults, "reset differs from fresh EQ")
        undo(it, ref, "reset")
        check("undo-reset", snapshot(it, ref, 41) == after, "plan not recovered")
    with independent(it, "undo-plan"):
        undo(it, ref, "plan")
        check("undo-plan", snapshot(it, ref, 41) == before, "original not recovered")

    with independent(it, "external-edit"):
        if "undo-plan" in it.failures:
            require(snapshot(it, ref, 41) == before, "external edit requires the original EQ")
        # Make an independent edit under a second key, then challenge the older inverse.
        apply(it, ref, "owned", changes=changes)
        apply(it, ref, "edit", changes=[dict(param="Peak2Gai", value=-7)])
        edited = snapshot(it, ref, 41)
        require(holds(after, edited, {"Peak2Gai": -7}), edited)
        result, error = it.call("plugins.undo_parameters_verified", dict(target_ref=ref, idempotency_key="owned"))
        remaining = snapshot(it, ref, 41)
        edit_preserved = (error or result.get("state") == "C") and holds(before, remaining, {"Peak2Gai": -7})
        apply(it, ref, "restore", changes=baseline)
        require(snapshot(it, ref, 41) == before, "original EQ snapshot did not hold")
        check("external-edit", edit_preserved, result)

    with independent(it, "advice", "key-conflict", "undo-advice"):
        if "external-edit" in it.failures:
            require(snapshot(it, ref, 41) == before, "advice requires the original EQ")
        bed = [(2560 * 2 ** (k / 6), 500) for k in range(-22, 17) if k]
        path = tone(it.out / "resonant.wav", *bed, (2500, 9000))
        advice = call(it, "audio.recommend_eq", path=path)
        fingerprint = "sha256:" + hashlib.sha256(Path(path).read_bytes()).hexdigest()
        require(advice["analysis"]["artifactFingerprint"] == fingerprint and advice["changes"], "missing bound advice")
        names = {f"peak_{i}_{key}": surface for i in range(1, 5) for key, surface in
                 dict(gain=f"Peak{i}Gai", frequency=f"Peak{i}Frq", on=f"Pe{i}On/Of", q=f"Peak {i} Q").items()}
        advised = {names[row["param"]]: row["value"] for row in advice["changes"]}
        preview, _ = it.call("plugins.apply_parameters_verified", dict(target_ref=ref, idempotency_key="eq",
                             changes=advice["changes"], recommendation=advice["recommendation"]))
        apply(it, ref, "eq", changes=advice["changes"], recommendation=preview["recommendation"])
        applied = snapshot(it, ref, 41)
        check("advice", applied != before and holds(before, applied, advised), applied)
        with independent(it, "key-conflict"):
            refused("forged", advice["changes"], recommendation=dict(preview["recommendation"], artifact_fingerprint="sha256:" + "0"*64))
            conflict = refused("eq", changes)
            check("key-conflict", conflict.get("idempotency_conflict") and snapshot(it, ref, 41) == applied, conflict)
        undo(it, ref, "eq")
        check("undo-advice", snapshot(it, ref, 41) == before, "advice not restored")
    with independent(it, "cancel-after-write"):
        if "undo-advice" in it.failures:
            require(snapshot(it, ref, 41) == before, "cancellation requires the original EQ")
        require(before["LoCutFrq"] != after["LoCutFrq"], "first cancellation row would be a no-op")
        mark = cancel_partial(it, ref, changes, before, after)
        restored = snapshot(it, ref, 41)
        writes = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
        check("cancel-after-write", restored == before and len(writes) == 2, writes)

    current = snapshot(it, ref, 41) if "cancel-after-write" in it.failures else restored
    require(current in (before, after), "unexpected EQ state before restart")
    expected = after if current == before else before
    apply(it, ref, "restart", changes=changes if current == before else baseline)
    require(snapshot(it, ref, 41) == expected, "plan did not hold before restart")
    it.server.stdin.close()
    it.server.wait(15)
    (it.out / "osc.trace").rename(it.out / "first.trace")
    start_surface(it)
    call(it, "project.inspect_session", scope="whole_project", domains=["tracks"])
    ref = insert_ref(it, 0)
    restart_feedback(it)
    require(snapshot(it, ref, 41) == expected, "host changed on restart")
    mark = len(trace(it))
    result, error = it.call("plugins.undo_parameters_verified", dict(target_ref=ref, idempotency_key="restart"))
    held = snapshot(it, ref, 41)
    writes = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
    check("restart", error and result.get("error") == "invalid_params" and result.get("write_attempted") is False
          and result.get("state") == "C" and result.get("operation") == "logic_plugins.undo_parameters_verified"
          and not writes and held == expected,
          (result, writes))


if __name__ == "__main__":
    raise SystemExit(run(points, measure))
