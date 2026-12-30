#!/usr/bin/env python3
"""Use under LIVE.lock with no documents open. Copy and discard a private mixed session."""
import argparse
import json
import shutil
import signal
import subprocess
import time
import uuid
from pathlib import Path
from types import SimpleNamespace

from recipe_runner import Live, label_matches
from session_fixture import copy as copy_session, rail_access, prepare_mixer, report_window, reveal_headers, select_track, unexpected
from probe_slot_kinds import modes, owned


def observe(it):
    owned(it)
    if any(it.get(it.pane(control), "AXValue") != 0 for control in ("play", "record")):
        raise RuntimeError("transport not proved stopped")
    area, = it.project_mixers(it.window())
    if area != it.mixer_area():
        raise RuntimeError("ambiguous Mixer")
    strips = [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]
    selected = it.get(area, "AXSelectedChildren")
    regions = [it.get(r, "AXSelected") for r in it.regions()]
    if selected is None or None in regions or not strips:
        raise RuntimeError("selection or strips unreadable")
    state = dict(tracks=it.read_tracks(), selected=it.read_tracks_selected(), regions=regions,
                 mixer=[strips.index(e) for e in selected], mode=modes(it)[0], strips=it.strips())
    if len(strips) != len(state["strips"]) or not all(state["tracks"]):
        raise RuntimeError("incomplete AX inventory")
    it.note(independent_ax=state)
    return state


def bus_leaf(it, source, bus, *, choose=False):
    owned(it)
    area, = it.project_mixers(it.window())
    strips = [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]
    children = it.ax.children(strips[source])
    button, = [e for e, kind in zip(children, it.slot_kinds(children))
               if kind == "output" and it.get(e, "AXRole") == "AXButton"]

    def menus():
        return [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXMenu"]

    if menus():
        raise RuntimeError("an unrelated menu is open")
    it.ax.perform(button, "AXPress")
    end = time.monotonic() + 5
    while not menus() and time.monotonic() < end:
        time.sleep(.05)
    menu, = menus()
    try:
        parent, = [e for e in it.ax.children(menu)
                   if it.L.matches(it.get(e, "AXTitle") or "", "outputPopupBusSubmenuTitle")]
        item, = [e for e, _ in it.ax.walk(parent, 5) if it.get(e, "AXRole") == "AXMenuItem"
                 and it.input_bus_leaf((it.get(e, "AXTitle") or "").partition("→")[0].strip(), bus)]
        status, mark = it.ax.f["AXUIElementCopyAttributeValue"](item, "AXMenuItemMarkChar", None)
        if status not in (0, -25212) or mark not in (None, "", "✓") or not it.get(item, "AXEnabled"):
            raise RuntimeError("bus menu leaf unavailable")
        title = it.get(item, "AXTitle")
        it.note(independent_bus=bus, title=title, checked=bool(mark))
        if choose:
            if mark or "→" in title or it.get(area, "AXSelectedChildren") != [strips[source]]:
                raise RuntimeError("host collision needs one selected source and a free bus")
            it.ax.perform(item, "AXPress")
            time.sleep(.8)
        return title, bool(mark)
    finally:
        if menus() == [menu]:
            it.ax.perform(menu, "AXCancel")
            time.sleep(.25)
        if menus():
            raise RuntimeError("output menu did not close")


def reply_summary(operation, reply):
    fields = " ".join(f"{key}={reply.get(key, '-')}" for key in ("state", "error", "hint"))
    if reply.get("issues"):
        fields += f" issues={reply['issues']}"
    for step in reply.get("steps") or []:
        result = step.get("result") or {}
        if result.get("state") == "C":
            fields += f" step={step.get('step_index')} operation={step.get('operation_id')} detail={result.get('detail')}"
    return " ".join(f"call={operation} {fields}".splitlines())


class RepairLive(Live):
    last_reply = ""

    def submit(self, method, params):
        if method == "tools/call":
            op = params["name"].removeprefix("logic_") + "." + params["arguments"]["command"]
            if op != "navigate.toggle_view":
                self.last_reply = reply_summary(op, {"hint": "no reply read yet"})
        return super().submit(method, params)

    def record_reply(self, op, params, front, start, result):
        reply, refused = super().record_reply(op, params, front, start, result)
        if op != "navigate.toggle_view" or refused:
            self.last_reply = reply_summary(op, reply)
        return reply, refused

    def failure(self, exc):
        message = unexpected(self, exc)
        if self.last_reply and self.last_reply not in message:
            return f"{self.last_reply} {message}"
        return message


# DeadlineClass.saga in OperationRegistry.swift: what the server itself allows one apply.
SAGA_SECONDS = 900


def call(it, operation, params):
    owned(it)
    tool, command = operation.split(".")
    front, start = it.front(), time.monotonic()
    result = it.send("tools/call", {"name": "logic_" + tool, "arguments": {
        "command": command, "params": params}},
        limit=SAGA_SECONDS + 30 if operation == "project.apply_session_repair" else 240)["result"]
    reply, refused = it.record_reply(operation, params, front, start, result)
    if refused:
        raise RuntimeError(reply_summary(operation, reply))
    return reply


def project_reference(report):
    project = report.get("project") or {}
    if not project.get("project_ref"):
        raise RuntimeError(f"project.inspect_session project={project.get('status')} "
                           f"ui_effects={report.get('ui_effects')} tracks={report.get('tracks', {}).get('reasons')}")
    return project["project_ref"]


def inspect(it, scope="selection"):
    report = call(it, "project.inspect_session", dict(allow_ui_navigation=scope != "whole_project", scope=scope,
                  domains=["tracks", "strips", "associations", "routing"]))
    reference = project_reference(report)
    row, = [r for r in report["tracks"]["rows"] if r["is_selected"]]
    return report, dict(schema="logic_pro_mcp_repair_policy.v1", project_ref=reference,
                        targets=[dict(handle="source", track_ref=row["track_ref"])])


def approval(plan):
    if not plan["executable"]:
        raise RuntimeError(f"blocked {plan['reasons']}")
    return dict(plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True, idempotency_key=str(uuid.uuid4()))


def observe_redraw(it):
    # Inserting or removing a strip discards Logic's painted peer labels.
    # Repaint both banks without changing mode, width, selection or filters.
    from session_fixture import _scroll_outputs
    current = observe(it)
    if not any(row.get("output") == {"text": "output"} for row in current["strips"]):
        return current
    window = owned(it)
    area, = it.project_mixers(window)
    parent = it.get(area, "AXParent")
    for key in ("mixerTypeFilterAudio", "mixerScrollToOutputsMenuItem"):
        _scroll_outputs(it, window, area, parent, key)
    return observe(it)


def wide_all(it, check, info):
    from session_fixture import select_mode
    select_mode(it, "mixerPresentationTracks")
    select_track(it, info["source"])
    before = observe(it)
    track, = before["selected"]
    source, = before["mixer"]

    def origin():
        return it.ax.frame(next(it.named_strips(it.mixer_area()))[1])[:2]
    home = origin()
    clipped = [s["name"] for s in before["strips"]
               if it.L.matches((s["output"] or {}).get("text", ""), "outputPopupOutputSubmenuTitle")]
    route = dict(kind="bus", number=info["missing_bus"])
    intent = dict(track=track, via="output", bus=info["missing_bus"])
    preview = call(it, "mixer.ensure_aux_bus_verified", intent)
    # A place between the two ends cannot be brought back without a scroll bar. The answer says where the Mixer stands.
    stands = origin()
    returned = stands == home or (preview.get("mixer_scroll_restored") is False
                                  and tuple(preview.get("mixer_origin_after") or ()) == tuple(stands))
    seen = observe(it)
    made = call(it, "mixer.ensure_aux_bus_verified", dict(intent, confirmed=True, allow_create_aux=True,
         confirmed_plan_hash=preview["confirmed_plan_hash"], idempotency_key=preview["idempotency_key"]))
    after = observe_redraw(it)
    check("wide_all", clipped and returned and made.get("state") == "A" and after["strips"][source]["output"] == route
          and sum(s["input"] == route for s in after["strips"]) == 1
          and len(after["strips"]) == len(before["strips"]) + 1, [clipped, returned, after])
    check("wide_preview_selection", (seen["selected"], seen["mixer"]) == (before["selected"], before["mixer"])
          and preview.get("selection_restored") is True,
          [before["selected"], before["mixer"], seen["selected"], seen["mixer"], preview.get("selection_restored")])


def collision(it, check, info):
    before = observe(it)
    bus = info["missing_bus"]
    report, policy = inspect(it, "whole_project")
    policy.update(outputs=[dict(target="source", bus=bus)], receivers=[dict(bus=bus, aux="new")])
    params = approval(call(it, "project.plan_session_repair", dict(snapshot_id=report["snapshot_id"],
                      policy=policy, allow_create_aux=True)))
    peer, = before["mixer"]
    route = dict(kind="bus", number=bus)
    bus_leaf(it, peer, bus, choose=True)
    occupied = observe_redraw(it)
    rows = list(occupied["strips"])
    aux, = [i for i, row in enumerate(rows) if row["input"] == route]
    rows.pop(aux)
    expected = list(before["strips"])
    expected[peer] = dict(expected[peer], output=route)
    check("competing_allocation", restored_baseline(dict(strips=expected), dict(strips=rows)) and occupied["tracks"] == before["tracks"], rows)
    for point in ("occupied_refusal", "occupied_retry"):
        owned(it)
        reply, refused = it.call("project.apply_session_repair", params)
        actual = observe(it)
        check(point, refused and reply.get("error") == "stale_snapshot"
              and reply.get("reason") == "allocation_bus_occupied" and reply.get("bus") == bus
              and reply.get("write_attempted") is False and actual == occupied, [reply, actual])
    # This is a host edit, never a server-owned receipt. Discard this copy on close.
    owned(it)
    undo, = [e for e, _ in it.ax.walk(it.get(it.app(), "AXMenuBar"), 3)
             if it.get(e, "AXIdentifier") == "undo:" and it.get(e, "AXEnabled")]
    it.ax.perform(undo, "AXPress")
    time.sleep(.8)
    restored = observe_redraw(it)
    check("competitor_inverse", restored_baseline(before, restored), "host undo did not restore the baseline")


def same_population(expected, actual, changed=()):
    """Logic does not draw the controls of strips outside the view: after a route change Stereo Out
    and Master lost only `automation` (13.0.1, 12-28). A key missing on one side of a strip other
    than the changed ones is unread, not a change. A value read on both sides must match, and a
    changed strip is compared strictly, as is everything outside the strips."""
    old, new = expected["strips"], actual["strips"]
    return (dict(expected, strips=None) == dict(actual, strips=None) and len(old) == len(new)
            and all(a == b if i in changed else all(a[k] == b[k] for k in a.keys() & b.keys())
                    for i, (a, b) in enumerate(zip(old, new))))


def restored_baseline(before, restored):
    # A stack off the edge can first expose automation after Undo. Compare
    # every observed value, including loss of any previously readable mode.
    rows = []
    for i, (old, new) in enumerate(zip(before["strips"], restored["strips"])):
        if ("automation" not in old and new.get("automation") == "read" and old.get("sliders") == 1
                and old.get("input") is None and old.get("output") is None):
            print("DIAG automation previously unread", i, new["name"], new["automation"], flush=True)
            new = {k: v for k, v in new.items() if k != "automation"}
        rows.append(new)
    return len(rows) == len(restored["strips"]) and dict(restored, strips=rows) == before


def verify_duplicate(outcome, duplicate, refused, terminal, events, undo_changed):
    if (events or undo_changed or duplicate.get("duplicate") is not True
            or terminal == "completed" and refused
            or any(duplicate.get(k) != v for k, v in outcome.items() if k not in ("duplicate", "trace_id"))):
        raise RuntimeError(f"replay mismatch {events} {duplicate}")


def replay(it, params, terminal="completed", *, aux=False):
    import ctypes as ct
    import objc
    key = params["idempotency_key"]
    status = call(it, "system.saga_status", dict(idempotency_key=key))
    record = status["record"]
    outcome = record["outcome"]
    if (status["idempotency_key"] != key or record["status"] != terminal
            or record.get("outcome_retained") is not True or not outcome.get("final_disposition")
            or any(outcome.get(k) != params[k] for k in ("idempotency_key", "plan_id", "digest"))
            or (terminal == "completed" and outcome.get("final_disposition") != "completed_verified")
            or (terminal == "cancelled" and (record.get("verified") is not True
                or outcome.get("saga_state") not in ("cancelled", "fullyCompensated")))
            or (aux and not outcome.get("aux_lifecycle", {}).get("receipt"))
            or (aux and terminal == "cancelled"
                and outcome.get("aux_compensation", {}).get("aux_removed") is not True)):
        raise RuntimeError(f"unexpected journal {record}")
    events = []

    # recipe_runner uses the system HIServices framework without the optional
    # ApplicationServices Python package. Keep the callback alive until removal.
    ptr = ct.c_void_p
    ax = ct.CDLL(it.L.HISERVICES + "/HIServices")
    cf = ct.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    callback = ct.CFUNCTYPE(None, ptr, ptr, ptr, ptr)

    @callback
    def event(_observer, element, _notification, token):
        try:
            role = it.get(objc.objc_object(c_void_p=element), "AXRole")
            if token == 1 or role in ("AXTextField", "AXCheckBox", None):
                events.append((token, role))
        except Exception:
            events.append((token, "unreadable"))

    ax.AXObserverCreate.argtypes = [ct.c_int, callback, ct.POINTER(ptr)]
    ax.AXObserverGetRunLoopSource.argtypes = [ptr]
    ax.AXObserverGetRunLoopSource.restype = ptr
    ax.AXObserverAddNotification.argtypes = [ptr, ptr, ptr, ptr]
    cf.CFRunLoopGetCurrent.restype = ptr
    cf.CFRunLoopAddSource.argtypes = cf.CFRunLoopRemoveSource.argtypes = [ptr, ptr, ptr]
    cf.CFRunLoopAddSource.restype = cf.CFRunLoopRemoveSource.restype = None
    cf.CFRunLoopRunInMode.argtypes = [ptr, ct.c_double, ct.c_bool]
    cf.CFStringCreateWithCString.argtypes = [ptr, ct.c_char_p, ct.c_uint32]
    cf.CFStringCreateWithCString.restype = ptr
    cf.CFRelease.argtypes = [ptr]
    cf.CFRelease.restype = None
    owned(it)
    app = it.app()
    observer = ptr()
    err = ax.AXObserverCreate(it.L.logic_pid(), event, ct.byref(observer))
    if err or not observer:
        raise RuntimeError(f"AX observer unavailable {err}")
    loop = cf.CFRunLoopGetCurrent()
    source = ax.AXObserverGetRunLoopSource(observer)
    mode = ptr.in_dll(cf, "kCFRunLoopDefaultMode")
    cf.CFRunLoopAddSource(loop, source, mode)
    try:
        for token, kind in enumerate(("AXMenuItemSelected", "AXValueChanged"), 1):
            label = cf.CFStringCreateWithCString(None, kind.encode(), 0x08000100)
            try:
                err = ax.AXObserverAddNotification(observer, objc.pyobjc_id(app), label, token)
            finally:
                cf.CFRelease(label)
            if err:
                raise RuntimeError(f"cannot count {kind} {err}")
        undo = it.read_undo_title()
        duplicate, refused = it.call("project.apply_session_repair", params)
        cf.CFRunLoopRunInMode(mode, .35, False)
        it.note(replay_notifications=events, replay_terminal=terminal)
        verify_duplicate(outcome, duplicate, refused, terminal, events, it.read_undo_title() != undo)
    finally:
        cf.CFRunLoopRemoveSource(loop, source, mode)
        cf.CFRelease(observer)


def seed_wrong_send(it, info):
    before = observe(it)
    track, = before["selected"]
    source, = before["mixer"]
    original = before["strips"][source]
    if original["sends"]:
        raise RuntimeError("expected empty source sends")
    wrong, desired = info["buses"]
    intent = dict(track=track, via="send", bus=wrong)
    preview = call(it, "mixer.ensure_aux_bus_verified", intent)
    call(it, "mixer.ensure_aux_bus_verified", dict(intent, confirmed=True,
         confirmed_plan_hash=preview["confirmed_plan_hash"], idempotency_key=preview["idempotency_key"]))
    it.names["track0"] = original["name"]
    mode = it.read_send0_mode()["mode"]
    if mode != "post_fader":
        report, _ = inspect(it, "whole_project")
        row, = [r for r in report["strips"]["rows"] if r.get("name") == original["name"]]
        occupied, = [r for r in row["send_slots"] if r["state"].startswith("occupied")]
        call(it, "mixer.set_send_mode_verified", dict(target_ref=row["mixer_strip_ref"],
             ordinal=occupied["ordinal"], expected_current=mode, mode="post_fader"))
    seeded = observe(it)
    if (seeded["strips"][source]["sends"] != [[dict(kind="bus", number=wrong), False]]
            or it.read_send0_mode()["mode"] != "post_fader"):
        raise RuntimeError("wrong send not observed on the source")
    return desired


def lifecycle(it, check, info, with_name=False):
    if with_name:
        desired = seed_wrong_send(it, info)
    bus = info["missing_bus"]
    before = observe(it)
    source, = before["mixer"]
    route = dict(kind="bus", number=bus)
    strips = before["strips"]
    free = all(s["input"] != route and s["output"] != route and all(x[0] != route for x in s["sends"])
               for s in strips)
    title, marked = bus_leaf(it, source, bus)
    check("free_bus", free and not marked and "→" not in title
          and strips[source]["output"] == dict(kind="stereo_output"), title)
    report, policy = inspect(it, "whole_project")
    policy.update(outputs=[dict(target="source", bus=bus)], receivers=[dict(bus=bus, aux="new")])
    request = dict(snapshot_id=report["snapshot_id"], policy=policy, allow_create_aux=True)
    if with_name:
        selected, = before["selected"]
        renamed = "Group " + before["tracks"][selected]
        request["names"] = [dict(target="source", name=renamed)]
        row, = [r for r in report["strips"]["rows"] if r.get("name") == before["tracks"][selected]]
        occupied, = [r for r in row["send_slots"] if r["state"].startswith("occupied")]
        policy["sends"] = [dict(target="source", observed_ordinal=occupied["ordinal"], bus=desired)]
        request["allow_replace_send"] = True
    plan = call(it, "project.plan_session_repair", request)
    check("preview_preserves_selection", before == observe(it), "population or selection changed")
    params = approval(plan)
    created = call(it, "project.apply_session_repair", params)
    after = observe_redraw(it)
    if with_name:
        names, strips = list(before["tracks"]), list(strips)
        names[selected] = renamed
        strips[source] = dict(strips[source], name=renamed, sends=[[dict(kind="bus", number=desired), False]])
        it.names["track0"] = renamed
        live, = [r for r in after["strips"] if r["name"] == renamed]
        check("combined_send_name", after["tracks"][selected] == renamed and live["sends"] == strips[source]["sends"]
              and it.read_send0_mode()["mode"] == "post_fader", live)
        before = dict(before, tracks=names, strips=strips)
    rows = list(after["strips"])
    aux, = [i for i, s in enumerate(rows) if s["input"] == route]
    receiver = rows.pop(aux)
    area, = it.project_mixers(it.window())
    items = [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]
    mode, = [it.get(e, "AXValue") for e in it.ax.children(items[aux]) if it.get(e, "AXRole") == "AXButton"
             and it.L.matches(it.get(e, "AXDescription") or "", "mixerChannelModeControl")]
    it.note(initial_aux_format=mode, volume=receiver.get("volume"), pan=receiver.get("pan"))
    check("created_return", isinstance(mode, str) and mode.strip() and receiver.get("volume") and receiver.get("pan")
          and receiver["output"] == dict(kind="stereo_output") and bool(receiver["name"])
          and not receiver["sends"] and not receiver["inserts"], receiver)
    expected = list(strips)
    expected[source] = dict(expected[source], output=route)
    title, marked = bus_leaf(it, source + int(aux <= source), bus)
    check("connection_and_peers", restored_baseline(dict(strips=expected), dict(strips=rows)) and marked and "→" in title, [title, rows])
    check("headers_and_selection", after == dict(before, strips=after["strips"],
          mixer=[source + int(aux <= source)]), after["selected"])
    replay(it, params, aux=True)
    check("replay", observe(it) == after, "duplicate changed project")
    removal = dict(receipt=created["aux_lifecycle"]["receipt"], confirmed=True)
    if not with_name:
        # Add an unrelated connection under a different owner. The original
        # repair must leave both sources and the shared return alone.
        candidates = [(i, j) for i, name in enumerate(after["tracks"])
                      for j, row in enumerate(after["strips"])
                      if name == info["peer"] == row["name"] and after["tracks"].count(name) == 1
                      and sum(s["name"] == name for s in after["strips"]) == 1
                      and i not in after["selected"] and row["output"] == dict(kind="stereo_output")]
        (track, peer), = candidates
        link = dict(track=track, via="output", bus=bus)
        preview = call(it, "mixer.ensure_aux_bus_verified", link)
        other = call(it, "mixer.ensure_aux_bus_verified", dict(link, confirmed=True,
                     idempotency_key=preview["idempotency_key"], confirmed_plan_hash=preview["confirmed_plan_hash"]))
        shared = observe(it)
        expected = list(after["strips"])
        expected[peer] = dict(expected[peer], output=route)
        check("reuse", same_population(dict(after, strips=expected), shared, changed={peer}),
              "second source did not reuse the return")
        owned(it)
        _, refused = it.call("mixer.remove_aux_bus_verified", removal)
        check("foreign_consumer", refused and observe(it) == shared, "shared return was not protected")
        call(it, "mixer.remove_aux_bus_verified", dict(receipt=other["receipt"], confirmed=True))
        check("unlink_only", same_population(after, observe(it), changed={peer}), "second unlink changed another route")
    call(it, "mixer.remove_aux_bus_verified", removal)
    restored = observe_redraw(it)
    check("owned_inverse", restored_baseline(before, restored), "baseline not restored")
    if with_name:
        replay(it, params, aux=True)
        check("replay_after_removal", observe(it) == restored, "historical repair ran again")


LIFECYCLE = ["free_bus", "preview_preserves_selection", "created_return", "connection_and_peers",
             "headers_and_selection", "replay", "owned_inverse"]


def check_population(info, names):
    if (info["tracks"] != 32 or len(info["rows"]) != 32 or len(names) != 32
            or names != [r["name"] for r in info["rows"]]):
        raise RuntimeError(f"expected 32 saved and reopened headers, saw {len(info['rows'])} and {names}")


def run(points, body, variants=()):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--session", type=Path, help="session_build cache directory")
    if any(key == "wide" for key, _, _ in variants):
        parser.add_argument("--wide-only", action="store_true")
    args = parser.parse_args()
    runs = [("repair", points, body), *variants]
    if getattr(args, "wide_only", False):
        runs = [r for r in runs if r[0] == "wide"]
    points = ([] if getattr(args, "wide_only", False) else ["fixture"]) + [name for _, labels, _ in runs for name in labels]
    args.out = args.out.resolve()
    args.out.mkdir(parents=True)
    it = RepairLive(args.binary, args.out, False)
    # A full Mixer scan matches thousands of AX labels. Reuse Live's loaded
    # ledger without changing logic_live_ax for other callers.
    it.L = SimpleNamespace(**vars(it.L))
    it.L.matches = lambda text, key: bool(text) and label_matches(text, it.labels[key])
    folder = args.out / ("session-" + uuid.uuid4().hex)
    results = {}

    def check(point, ok, observed):
        if not ok:
            raise RuntimeError(f"{point} {str(observed)[:240]}")
        results[point] = True

    def timeout(*_):
        raise TimeoutError("probe deadline")

    problem = "not reached"
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(120)
    problems = {}
    try:
        project, info = copy_session(folder, args.session)
        it.note(session_fixture=info)
        it.start()
        for scenario, labels, test in runs:
            # Each scenario has its own limit. One limit for all five ended the last
            # apply after 18 s, because the four before it had used 520 of 540 s.
            signal.alarm(420 if scenario == "wide" else SAGA_SECONDS + 120)
            it.last_reply = ""
            if it.osa("get count of documents") != "0":
                raise RuntimeError("expected all documents closed")
            it.copy = Path(info["flat"]) if scenario == "sort" else project
            it.held = None
            subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=20)
            it.bring("com.apple.logic10")
            it.pinned_document = str(it.copy)
            it.ready()
            owned(it)
            with it.mixer_for_read(), report_window(it):
                if scenario != "wide":
                    prepare_mixer(it)
                if scenario not in ("sort", "wide"):
                    saved_strips = it.strips()
                    with rail_access(it):
                        names = it.read_tracks()
                        if names != info["visible"]:
                            raise RuntimeError(f"reopened rail differs: {names}")
                        names = reveal_headers(it, [row["name"] for row in info["rows"]])
                        check_population(info, names)
                        index = select_track(it, info["source"], rail_only=True)
                    prepare_mixer(it)
                    if scenario == "repair":
                        state = observe(it)
                        def routing(rows):
                            return [(s["name"], s["input"], s["output"], s["sends"]) for s in rows]

                        check("fixture", state["selected"] == [index] and len(state["mixer"]) == 1
                              and state["strips"][state["mixer"][0]]["name"] == info["source"]
                              and routing(saved_strips) == routing(info["strips"])
                              and all(state["tracks"].count(n) == 1 for n in info["hidden"]), state)
                try:
                    test(it, check, info)
                except TimeoutError:
                    raise
                except Exception as exc:
                    failure = it.failure(exc)
                    for label in labels:
                        problems[label] = failure
            owned(it)
            it.osa(f"close (every document whose path is {json.dumps(str(it.copy))}) saving no")
            it.pinned_document = it.held = None
    except Exception as exc:
        problem = it.failure(exc)
    finally:
        signal.alarm(45)
        try:
            if it.server:
                try:
                    it.server.stdin.close()
                except BrokenPipeError:
                    pass
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(5)
            if folder.is_dir():
                for path in folder.glob("*.logicx"):
                    if it.osa("get count of documents") == "0":
                        break
                    it.osa(f"close (every document whose path is {json.dumps(str(path))}) saving no")
                if it.osa("get count of documents") != "0":
                    raise RuntimeError("could not verify copy closed")
                shutil.rmtree(folder)
                results["cleanup"] = True
        except Exception as exc:
            problem += " cleanup " + it.failure(exc)
        signal.alarm(0)
        it.record.close()
    for point in points + ["cleanup"]:
        print(f"PASS {point}" if point in results else f"FAIL {point} {problems.get(point, problem)}")
    print(f"RESULT {len(results)}/{len(points)+1}")
    return int(len(results) != len(points)+1)


if __name__ == "__main__":
    raise SystemExit(run(LIFECYCLE[:-1] + ["reuse", "foreign_consumer", "unlink_only", "owned_inverse"], lifecycle,
                         variants=[("wide", ["wide_all", "wide_preview_selection"], wide_all), ("collision", ["competing_allocation", "occupied_refusal", "occupied_retry",
                                                 "competitor_inverse"], collision)]))
