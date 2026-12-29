#!/usr/bin/env python3
"""Run under LIVE.lock on the fixture’s first Channel EQ and a fresh Compressor."""
import hashlib
import json
import re
import time
from pathlib import Path

from probe_299 import apply, call, holds, independent, insert_ref, require, run, snapshot, start_surface, trace, unchanged, undo
from recipe_runner import tone


points = ["snapshot", "invalid-later-row", "all-bands", "diff", "reset", "undo-reset",
          "undo-plan", "external-edit", "advice", "key-conflict", "undo-advice", "cancel-after-write", "restart", "cancel-with-edit"]


def cancellation_rows(result, changes, before, after, edited):
    name = changes[0]["param"]
    require(result.get("state") == "C" and result.get("success") is False
            and "cancel" in result.get("hint", "").lower() and result.get("written_count") == 1, result)
    rows = result["entries"]
    require(len(rows) == len(changes) and all(
        row["request_index"] == i and row["param"] == change["param"]
        and row["status"] == ("applied" if i == 0 else "not_attempted")
        and row["write_attempted"] is (i == 0) for i, (row, change) in enumerate(zip(rows, changes))), rows)
    require((rows[0]["control_before"], rows[0]["observed_before"]) == before[name]
            and (rows[0]["control_after"], rows[0]["observed_after"]) == after[name], rows[0])
    restoration = result["restoration"]
    inverse, = [row for row in restoration["entries"] if row["param"] == name]
    require([(row["param"], row["status"]) for row in restoration["entries"] if row["param"] != name]
            == ([("Thrs", "also_changed")] if edited else []), restoration)
    require(restoration["outcome"] == ("partially_restored" if edited else "fully_restored")
            and inverse["param"] == name and inverse["status"] == "restored" and inverse["write_attempted"] is True
            and inverse["observed"] == inverse["before"] == before[name][1] and inverse["written"] == after[name][1],
            restoration)
    require([row["param"] for row in result["also_changed"]] == (["Thrs"] if edited else []), result["also_changed"])


def cancel_partial(it, ref, changes, before, after, slider=None):
    name = changes[0]["param"]
    slot = 4 if slider is not None else 9
    address = f"/3/par{slot}"
    echo = f" R /3/value{slot} "
    mark = len(trace(it))
    key = "interrupt-edit" if slider is not None else "interrupt"
    request = it.submit("tools/call", {"name": "logic_plugins", "arguments": {
        "command": "apply_parameters_verified", "params": dict(target_ref=ref, changes=changes,
                                                              confirmed=True, idempotency_key=key)}})
    end = time.monotonic() + 30
    while time.monotonic() < end:
        events = trace(it)[mark:]
        first = next((i for i, line in enumerate(events) if f" T {address} " in line), None)
        if first is not None and any(echo in line and line.split(echo)[1].strip() == after[name][1]
                                     for line in events[first+1:]):
            it.server.stdin.write(json.dumps({"jsonrpc": "2.0", "method": "notifications/cancelled",
                                              "params": {"requestId": request, "reason": "probe"}}) + "\n")
            it.server.stdin.flush()
            if slider is not None:
                slider(True)
            it.note(cancel_sent=request, monotonic_ns=time.monotonic_ns(), trigger=events[first:])
            reply = it.receive(request)
            sent = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
            it.note(cancelled=reply, writes_at_reply=sent)
            text = (reply.get("result", {}).get("content") or [{}])[0].get("text", "{}")
            result = json.loads(text)
            cancellation_rows(result, changes, before, after, slider is not None)
            # A reply can precede shielded cleanup. Wait for the inverse, then verify by a fresh page walk.
            while time.monotonic() < end:
                writes = [line for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
                if len(writes) >= 2:
                    time.sleep(4)
                    writes = [line.split()[2:] for line in trace(it)[mark:] if re.search(r" T /3/par\d+ ", line)]
                    require(len(writes) == 2 and all(addr == address and abs(float(raw) - value) < 1e-6
                            for (addr, raw), value in zip(writes, (after[name][0], before[name][0]))), writes)
                    return mark, result
                time.sleep(.05)
            break
        time.sleep(.005)
    raise RuntimeError("no forward write and inverse observed")


def user_edit(traffic, old):
    """The last Threshold reported that differs from `old`, as (text, control). Slot 2 is Threshold on page 1 and a
    switch on page 2, and a page refresh repeats old values (13.0.1): only a dB text counts, with the number sent
    just before it."""
    number, found = None, None
    for line in traffic:
        if " R /3/par2 " in line:
            number = float(line.split(" R /3/par2 ")[1])
        elif " R /3/value2 " in line:
            text = line.split(" R /3/value2 ")[1].strip()
            if text.endswith("dB") and text != old:
                found = text, number
    require(found, "the user's step was not reported")
    return found


def cancel_with_edit(it, check):
    call(it, "plugins.insert_verified", track=0, insert=1, plugin="Compressor", expected_name=it.names["track0"],
         mode="duplicate_applyback", project_expected_path=str(it.copy))
    ref = insert_ref(it, 1)
    before = snapshot(it, ref, 20)
    changes = [dict(param="Attack", value=5), dict(param="Release", value=160)]
    apply(it, ref, "edit-reference", changes=changes)
    after = snapshot(it, ref, 20)
    require(holds(before, after, {"Attack": 5, "Release": 160}) and after["Attack"] != before["Attack"], after)
    undo(it, ref, "edit-reference")
    require(snapshot(it, ref, 20) == before, "Compressor baseline not restored")

    def editors():
        return [w for w in it.get(it.app(), "AXWindows") if it.get(w, "AXSubrole") == "AXDialog"
                and it.get(w, "AXTitle") == it.names["track0"] and not it.get(w, "AXModal")
                and any(it.get(e, "AXRole") == "AXStaticText" and it.get(e, "AXValue") == "Compressor"
                        for e, _ in it.ax.walk(w, 6))]

    if not editors():
        strip, = [e for e in it.ax.children(it.mixer_area()) if it.get(e, "AXRole") == "AXLayoutItem"
                  and it.strip(e)["name"] == it.names["track0"]]
        button, = [b for g in it.ax.children(strip) if it.get(g, "AXDescription") == "Compressor"
                   for b in it.ax.children(g) if it.get(b, "AXRole") == "AXButton"
                   and it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]
        it.ax.perform(button, "AXPress")
    end = time.monotonic() + 5
    while not editors() and time.monotonic() < end:
        time.sleep(.1)
    editor, = editors()
    try:
        def slider(step=False):
            """The Threshold value; with step, after a user's step on it. The refresh of a page opens the window anew
            (13.0.1), so the slider is looked up each time."""
            end, status = time.monotonic() + 3, None
            while time.monotonic() < end:
                for window in editors():
                    for e in [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == "AXSlider"
                              and it.get(e, "AXDescription") == "Threshold"]:
                        status = it.ax.perform(e, "AXIncrement") if step else 0
                        value = it.get(e, "AXValue")
                        if status == 0 and value is not None:
                            if step:
                                it.note(user_step=value)
                            return value
                time.sleep(.02)
            raise RuntimeError(f"no Threshold slider answered, last status {status}")
        initial = slider()
        mark, receipt = cancel_partial(it, ref, changes, before, after, slider)
        traffic = trace(it)[mark:]
        first = next(i for i, line in enumerate(traffic) if " T /3/par4 " in line)
        edit, control = user_edit(traffic[first+1:], before["Thrs"][1])
        restored = snapshot(it, ref, 20)
        require(restored["Thrs"] == (control, edit), ("Threshold edit changed during rollback", control, edit, restored))
        for row in receipt["also_changed"] + receipt["restoration"]["entries"]:
            if row["param"] == "Thrs":
                require((row["control_before"], row["before"]) == before["Thrs"]
                        and (row["control_after"], row["after"]) == restored["Thrs"], (row, before["Thrs"], restored["Thrs"]))
        final = slider()
        check("cancel-with-edit", final is not None and float(final) > float(initial)
              and edit != before["Thrs"][1]
              and restored == dict(before, Thrs=restored["Thrs"]), (edit, restored))
    finally:
        for window in editors():
            it.ax.perform(it.get(window, "AXCloseButton"), "AXPress")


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
        mark, _ = cancel_partial(it, ref, changes, before, after)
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

    with independent(it, "cancel-with-edit"):
        cancel_with_edit(it, check)


if __name__ == "__main__":
    raise SystemExit(run(points, measure))
