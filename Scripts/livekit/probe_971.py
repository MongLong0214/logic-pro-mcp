#!/usr/bin/env python3
"""Run under LIVE.lock with Logic stopped and no documents open."""
import time
import uuid

from session_fixture import rail_access, select_track, wait_for

from probe_967 import LIFECYCLE, approval, call, inspect, lifecycle, observe, owned, project_reference, replay, run


def repair(it, check, info):
    before = observe(it)
    track, = before["selected"]
    strip, = before["mixer"]
    original = before["tracks"][track]
    if not original or original != before["strips"][strip]["name"]:
        raise RuntimeError("need one coupled track and strip")
    renamed = "Repair " + original
    if renamed in before["tracks"]:
        raise RuntimeError("probe name already present")
    report, policy = inspect(it, "whole_project")
    request = dict(snapshot_id=report["snapshot_id"], policy=policy,
                   names=[dict(target="source", name=renamed)])
    refs = [row["track_ref"] for row in report["tracks"]["rows"] if row.get("track_ref")]
    invalid = dict(request, policy=dict(policy, presentation=dict(sort=dict(
        criterion="track_name", inverse_criterion="creation_date", expected_order=refs))))
    blocked = call(it, "project.plan_session_repair", invalid)
    if (blocked.get("executable") is not False or "sort_preservation_adapter_unavailable" not in blocked["reasons"]
            or not any(step.get("kind") == "name" for step in blocked["steps"])
            or blocked["steps"][-1].get("kind") != "track_sort"):
        raise RuntimeError(f"missing full-plan blockers {blocked}")
    owned(it)
    bad = dict(plan_id=blocked["plan_id"], digest=blocked["digest"], confirmed=True,
               idempotency_key=str(uuid.uuid4()))
    undo = it.read_undo_title()
    reply, rejected = it.call("project.apply_session_repair", bad)
    check("invalid_final_action", rejected and reply.get("write_attempted") is False
          and observe(it) == before and it.read_undo_title() == undo, reply)
    stale = approval(call(it, "project.plan_session_repair", dict(request,
                     names=[dict(target="source", name=renamed + " stale")])))
    params = approval(call(it, "project.plan_session_repair", request))
    owned(it)
    _, rejected = it.call("project.apply_session_repair", dict(params, digest="0"*64))
    check("wrong_digest", rejected and observe(it) == before, "wrong digest accepted or AX changed")
    call(it, "project.apply_session_repair", params)
    after = observe(it)
    names, rows = list(before["tracks"]), list(before["strips"])
    names[track] = renamed
    rows[strip] = dict(rows[strip], name=renamed)
    check("approved_name", after == dict(before, tracks=names, strips=rows), after["tracks"])
    owned(it)
    _, rejected = it.call("project.apply_session_repair", stale)
    check("stale_name_plan", rejected and observe(it) == after, "old plan overwrote a newer name or was accepted")
    report, policy = inspect(it, "whole_project")
    matching = call(it, "project.plan_session_repair", dict(request, snapshot_id=report["snapshot_id"], policy=policy))
    call(it, "project.apply_session_repair", approval(matching))
    check("matching_name", observe(it) == after, "matching goal changed AX")
    lifecycle(it, check, info, with_name=True)


def press_header(it, window, index):
    import objc
    import Quartz as Q
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    hit_test = api["AXUIElementCopyElementAtPosition"]
    header = it.headers(window)[index]
    x, y, w, h = it.ax.frame(header)
    label = it.get(header, "AXDescription") or ""
    fields = [e for e in it.ax.children(header) if it.get(e, "AXRole") == "AXTextField"
              and it.get(e, "AXDescription") and it.get(e, "AXDescription") in label]
    points = [(x + w*u, y + h*v) for v in (.25, .5, .75) for u in (.65, .45, .8, .3)]
    if len(fields) == 1 and it.ax.frame(fields[0]):
        a, b, c, d = it.ax.frame(fields[0])
        points.append((a + c/2, b + d/2))
    for point in points:
        status, hit = hit_test(it.app(), *point, None)
        if status or hit is None or (hit != header and fields != [hit]):
            continue
        if (owned(it) != window or it.get(it.app(), "AXMainWindow") != window
                or it.headers(window)[index] != header or it.read_tracks_selected() != [index]
                or hit_test(it.app(), *point, None) != (0, hit)):
            raise RuntimeError("lost selected header before click")
        for kind in (Q.kCGEventLeftMouseDown, Q.kCGEventLeftMouseUp):
            Q.CGEventPost(Q.kCGHIDEventTap, Q.CGEventCreateMouseEvent(None, kind, point, Q.kCGMouseButtonLeft))
        return
    raise RuntimeError(f"no verified hit on selected header {index} {label}")


def focus_rail(it):
    window = owned(it)
    index, = it.read_tracks_selected()
    with rail_access(it, index):
        press_header(it, window, index)
        header = it.headers(window)[index]
        rail = it.get(header, "AXParent")

        def landed():
            focus = it.get(it.app(), "AXFocusedUIElement")
            return (focus is not None and rail is not None
                    and (focus in (rail, header) or it.get(focus, "AXParent") == header)
                    and list(it.get(rail, "AXSelectedChildren") or []) == [header])

        wait_for(landed, "focus on the selected track header")
    if owned(it) != window or it.read_tracks_selected() != [index]:
        raise RuntimeError("window or selection changed while focusing the rail")


def wrong_route(it, check, info):
    goal = info["wrong_route"]
    index = select_track(it, goal["track"])
    focus_rail(it)
    before = observe(it)
    source, = before["mixer"]
    row = before["strips"][source]
    if before["selected"] != [index] or row["name"] != goal["track"] or row["output"] != goal["actual"]:
        raise RuntimeError("wrong route is not coupled to the selected track")
    report, policy = inspect(it, "whole_project")
    policy["outputs"] = [dict(target="source", output=goal["expected"])]
    params = approval(call(it, "project.plan_session_repair", dict(snapshot_id=report["snapshot_id"], policy=policy)))
    expected = list(before["strips"])
    expected[source] = dict(row, output=goal["expected"])
    for point in ("approved_route", "route_replay"):
        if point == "route_replay":
            replay(it, params)
        else:
            call(it, "project.apply_session_repair", params)
        after = observe(it)
        check(point, after == dict(before, strips=expected), after["strips"])


def presentation(it, check, info):
    # Use the flat population before adding the mixed topology.
    def shown():
        switches = [e for e, _ in it.ax.walk(owned(it), 12) if it.get(e, "AXRole") == "AXCheckBox"
                    and it.L.matches((it.get(e, "AXDescription") or "").split("   ")[0], "trackHiddenViewControl")]
        if not switches:
            return False
        control, = switches
        value = it.get(control, "AXValue")
        if value not in (0, 1):
            raise RuntimeError("hidden view unreadable")
        return bool(value)

    with rail_access(it):
        if not shown():
            it.press_menu(["trackMenuBar", "toggleHideViewMenuItem"])
            wait_for(shown, "hidden track view")
        names = it.read_tracks()
        if not shown() or names != info["flat_names"] or not all(names) or len(set(names)) != len(names):
            raise RuntimeError("flat unique-name fixture required")
    expected = sorted(names, key=str.casefold)
    if names == expected:
        raise RuntimeError("sort needs a nontrivial permutation")

    def plan(view=None):
        focus_rail(it)
        report = call(it, "project.inspect_session", dict(domains=["tracks"], scope="whole_project",
                      allow_ui_navigation=True))
        reference = project_reference(report)
        rows = report["tracks"]["rows"]
        if [r["name"] for r in rows] != it.read_tracks() or len(rows) != len(expected):
            raise RuntimeError("inspection does not match the complete rail")
        refs = {r["name"]: r["track_ref"] for r in rows}
        intent = dict(sort=dict(criterion="track_name", inverse_criterion="creation_date",
                      expected_order=[refs[name] for name in expected]))
        if view is not None:
            intent["mixer_visible"] = view
        policy = dict(schema="logic_pro_mcp_repair_policy.v1", targets=[], presentation=intent,
                      project_ref=reference)
        return approval(call(it, "project.plan_session_repair", dict(snapshot_id=report["snapshot_id"], policy=policy)))

    start = observe(it)
    if start["tracks"] != names:
        raise RuntimeError("sort setup changed")
    params = plan(False)
    call(it, "project.apply_session_repair", params)
    check("whole_order", it.read_tracks() == expected, it.read_tracks())
    check("final_view", it.read_mixer_visible() is False, it.read_mixer_visible())
    call(it, "project.apply_session_repair", plan(True))
    after = observe(it)
    check("view_return", after["tracks"] == expected and it.read_mixer_visible()
          and sorted(after["strips"], key=str) == sorted(start["strips"], key=str), after["tracks"])
    undo = it.read_undo_title()
    call(it, "project.apply_session_repair", plan())
    check("matching_sort", observe(it) == after and it.read_undo_title() == undo, "matching order changed")
    replay(it, params)
    check("historical_view_replay", observe(it) == after, "old key changed current visibility")


def cancel(it, check, _info):
    before = observe(it)
    selected, = before["selected"]
    report, policy = inspect(it, "whole_project")
    goal = "Repair cancellation"
    if goal in before["tracks"]:
        raise RuntimeError("cancellation name collision")
    params = approval(call(it, "project.plan_session_repair", dict(snapshot_id=report["snapshot_id"],
                      policy=policy, names=[dict(target="source", name=goal)])))
    cancel_after(it, check, params, before, lambda: it.read_tracks()[selected] == goal)


def cancel_aux(it, check, info):
    bus = info["missing_bus"]
    before = observe(it)
    source, = before["mixer"]
    report, policy = inspect(it, "whole_project")
    policy.update(outputs=[dict(target="source", bus=bus)], receivers=[dict(bus=bus, aux="new")])
    params = approval(call(it, "project.plan_session_repair", dict(snapshot_id=report["snapshot_id"],
                      policy=policy, allow_create_aux=True)))
    route = dict(kind="bus", number=bus)

    def connected():
        strips = it.strips()
        returns = [i for i, s in enumerate(strips) if s["input"] == route]
        return (len(strips) == len(before["strips"]) + 1 and len(returns) == 1
                and strips[source + int(returns[0] <= source)]["output"] == route)

    cancel_after(it, check, params, before, connected, "aux_")


def cancel_after(it, check, params, before, landed, prefix=""):
    owned(it)
    start, front = time.monotonic(), it.front()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    while not landed() and time.monotonic()-start < 140:
        time.sleep(.04)
    check(prefix + "forward_seen", landed(), "no observed forward change")
    _, refused = it.call("system.saga_cancel", dict(idempotency_key=params["idempotency_key"]))
    reply = it.receive(request, limit=180)["result"]
    it.record_reply("project.apply_session_repair", params, front, start, reply)
    check(prefix + "cancel_restores", not refused and observe(it) == before, "cancellation missed or AX changed")
    owned(it)
    replay(it, params, "cancelled", aux=prefix == "aux_")
    check(prefix + "cancel_replay", observe(it) == before, "cancelled key changed project")


if __name__ == "__main__":
    raise SystemExit(run(["invalid_final_action", "wrong_digest", "approved_name", "stale_name_plan", "matching_name"]
                         + LIFECYCLE + ["combined_send_name", "replay_after_removal"], repair, variants=[
        ("route", ["approved_route", "route_replay"], wrong_route),
        ("cancel_aux", ["aux_forward_seen", "aux_cancel_restores", "aux_cancel_replay"], cancel_aux),
        ("cancel", ["forward_seen", "cancel_restores", "cancel_replay"], cancel),
        ("sort", ["whole_order", "final_view", "view_return", "matching_sort", "historical_view_replay"], presentation),
    ]))
