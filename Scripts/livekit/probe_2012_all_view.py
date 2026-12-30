#!/usr/bin/env python3
"""#2012. Run under LIVE.lock on an empty, running Logic host."""
import argparse
from contextlib import contextmanager
import json
import shutil
import signal
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from recipe_runner import FIXTURE
from probe_menu_interruptions import LiveMenu, failure, logic, window_reading
from probe_slot_kinds import modes, owned, require, select_mode, setup, stack_routes


def verify(reply, names, pairs):
    rows = reply["strips"]["rows"]
    refs = [r.get("mixer_strip_ref") for r in rows]
    missing = [(i, r.get("reason") or "missing strip-specific reason") for i, r in enumerate(rows) if not refs[i]]
    bindings = (reply.get("associations") or {}).get("rows", [])
    actual = [(b["track_index"], refs.index(b["mixer_strip_ref"]) if b.get("mixer_strip_ref")
               and b["mixer_strip_ref"] in refs else -1) for b in bindings]
    required = set(pairs.items())
    summary = dict(strips=len(rows), references=len(refs)-len(missing), pairings=actual,
                   refusals=missing, reasons=reply["strips"].get("reasons"),
                   association_reasons=(reply.get("associations") or {}).get("reasons"))
    require(bool(names) and [(r["strip_index"], r.get("name")) for r in rows] == list(enumerate(names))
            and len(set(filter(None, refs))) == len(rows)-len(missing)
            and all(reason in ("physical_binding_missing", "physical_binding_nonunique")
                    and i not in pairs.values() for i, reason in missing)
            and len(actual) == len(set(actual)) and all(pairs.get(i) == j for i, j in actual)
            and required <= set(actual) and 1 in pairs and (1, pairs[1]) in actual, str(summary))
    return summary


def region_selection(it):
    items = it.regions()
    flags = [it.get(item, "AXSelected") for item in items]
    require(all(flag in (0, 1) for flag in flags), f"region selection unreadable {flags}")
    return list(zip(it.region_details(items), flags))


def routing(it, report, state):
    stereo = dict(kind="stereo_output")
    bus = it.read_strip(1, "sends")
    require(len(bus) == 1 and bus[0][0].get("kind") == "bus", f"expected one return send: {bus}")
    other = it.read_strip(0, "sends")[0][0]
    require(other.get("kind") == "bus" and other != bus[0][0], "need distinct return buses")
    def selected_routes():
        return it.read_strip(0, "output"), it.read_strip(0, "sends")

    def snapshot():
        return state(), region_selection(it)

    baseline = snapshot()
    untouched = selected_routes()
    require(untouched[0] and untouched[1], f"unreadable selected strip: {untouched}")
    for field, op, start, end in [
            ("output", "set_output_verified", stereo, other),
            # Logic 13 switched Post Pan to Post Fader on Stereo Output.
            # Exercise replacement between existing returns in both directions.
            ("sends", "set_send_output_verified", bus[0][0], other)]:
        with point(it, op):
            if field == "output":
                it.match_bus_format(1, other)
                require(snapshot() == baseline, "format setup changed the routing view or selection")
            for direction, old, new in [("write", start, end), ("restore", end, start)]:
                def slot():
                    value = it.read_strip(1, field)
                    if field == "output":
                        return value
                    (route, bypass), = value
                    require(bypass == bus[0][1], "send bypass changed")
                    return route

                ref = it.reference(1)
                params = dict(target_ref=ref, expected_current=old, destination=new)
                if field == "sends":
                    params.update(ordinal=it.send_ordinal(), replace_existing=True)
                previous = slot()
                require(selected_routes() == untouched, f"selected strip changed before {op} {direction}")
                require(previous == old and snapshot() == baseline, f"{op} expected={old} AX={previous} or UI drift")
                body, refused = it.call("mixer." + op, params)
                time.sleep(.4)
                observed = slot()
                peer = selected_routes()
                require(peer == untouched, f"{op} {direction} changed selected strip: {untouched} -> {peer}")
                require(observed == new and not refused and body.get("after") == new
                        and body.get("state") == "A" and body.get("verified") is True,
                        f"{op} {direction} AX={observed} checkpoint={body.get('verification_checkpoint')} "
                        f"state={body.get('state')} verified={body.get('verified')} "
                        f"checks={body.get('send_checks_before')} -> {body.get('send_checks_after')} receipt={body}")
                report(op+"."+direction, dict(before=previous, after=observed))
                require(snapshot() == baseline, "view, selection or scroll changed after " + op)
    if hasattr(it, "errors"):
        require(not any(op in it.errors for op in ("set_output_verified", "set_send_output_verified")),
                "incomplete routing observations")
    report("All.routing_ui", "restored")


def check_layout(view, names, filters):
    require(len(names) == {"Tracks": 11, "All": 30}[view]
            and filters == [1]*8, f"{view} strips={len(names)} filters={filters} names={names}")


def layout(it, view):
    mixer, = it.project_mixers(owned(it))
    groups = [it.ax.children(e) for e, _ in it.ax.walk(it.get(mixer, "AXParent"), 6)
              if it.get(e, "AXRole") == "AXGroup"]
    matches = [g for g in groups if len(g) == 8 and all(it.get(e, "AXRole") == "AXCheckBox" for e in g)]
    boxes = matches[0] if len(matches) == 1 else []
    names = it.read_strip_names()
    return names, [it.get(e, "AXValue") for e in boxes]


def sample_complete(status, landed, readings):
    # A single AX traversal took 995 ms in All. Always collect the second
    # observation before applying the budget for additional settlement.
    return status or landed or (len(readings) >= 2 and readings[-1]["ms"] >= 850)


def selection_reader(it, view, names, tracks):
    window = owned(it)
    area, = it.project_mixers(window)
    held = it.headers()
    rail = it.get(held[0], "AXParent")
    require(len(held) == len(tracks), "track rail changed")

    def header_selection():
        require([h for h in it.ax.children(rail) if it.get(h, "AXRole") == "AXLayoutItem"] == held,
                "header identities moved")
        flags = [it.get(h, "AXSelected") for h in held]
        require(all(value in (0, 1) for value in flags), f"unreadable selection {flags}")
        return [i for i, value in enumerate(flags) if value]

    def choose(index):
        require(owned(it) == window, "lost project window")
        owner = it.get(area, "AXWindow")
        require(owner == window or (owner is None and list(it.project_mixers(window)) == [area]),
                "lost original Mixer")

        def rows():
            return [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXLayoutItem"]

        items = rows()
        require(len(items) == len(names) and it.strip(items[index])["name"] == names[index],
                "strip census changed")
        start = time.monotonic()
        status = it.ax.set(area, "AXSelectedChildren", [items[index]])
        readings = []
        while True:
            time.sleep(.08)
            items = rows()
            selected = it.get(area, "AXSelectedChildren")
            indices = None if selected is None else [items.index(e) if e in items else -1 for e in selected]
            headers = header_selection()
            readings.append(dict(ms=round((time.monotonic()-start)*1000), strips=indices, headers=headers))
            landed = (status == 0 and indices == [index] and len(readings) > 1
                      and readings[-2]["strips"] == indices and readings[-2]["headers"] == headers)
            if sample_complete(status, landed, readings):
                break
        current = [next((it.get(e, "AXDescription") for e in it.ax.children(h)
                         if it.get(e, "AXRole") == "AXTextField"), None) for h in held]
        it.note(view=view, select=index, name=names[index], status=status, readings=readings,
                headers=current, landed=landed)
        require(current == tracks and len(items) == len(names), f"population moved selecting {index}")
        if not landed:
            print(view, "selection unavailable", index, names[index], status, readings, file=sys.stderr)
            return None
        return headers
    return choose


def pair_walk(tracks, names, choose, require_duplicate=True, pairs=None):
    # Challenge from a different header. A trackless return can retain the
    # preceding track, even when that track and return have identical names.
    anchors = [names.index(tracks[i]) for i in (0, 1) if names.count(tracks[i]) == 1]
    require(len(anchors) == 2, "missing selection anchors")
    if pairs is None:
        pairs = {}
    unavailable = []
    for j in range(len(names)):
        selected = choose(j)
        if selected is None:
            unavailable.append(j)
        if selected is not None and len(selected) == 1:
            other = int(selected == [0])
            require(choose(anchors[other]) == [other], "anchor did not land")
            landed = choose(j)
            if landed is None:
                unavailable.append(j)
            if landed is None or landed == [other]:
                continue
            require(landed == selected, f"unstable header for strip {j}: {selected}, {landed}")
            i, = landed
            require(i not in pairs, f"multiple strips select header {i}")
            pairs[i] = j
    unresolved = [j for j in unavailable if any(i not in pairs and name == names[j]
                                                for i, name in enumerate(tracks))]
    require(not unresolved, f"unverified candidate strips {unresolved}, observed pairs {pairs}")
    duplicate = tracks.index("Probe return 3") if "Probe return 3" in tracks else None
    require(0 in pairs and 1 in pairs and (duplicate in pairs or (not require_duplicate and duplicate is None))
            and len(names) > len(pairs),
            f"incomplete Mixer observations {pairs}")
    # The duplicate is R11's MIDI region owner. Finish on an ordinary
    # audio track, away from that region and the scrolled right edge.
    require(choose(pairs[0]) == [0] and choose(pairs[1]) == [1], "final header not selected")
    return pairs


@contextmanager
def point(it, name):
    try:
        yield
    except TimeoutError:
        raise
    except Exception as exc:
        if not hasattr(it, "errors"):
            raise
        reading = window_reading(it)
        it.note(point=name, error=failure(exc), window=reading)
        it.errors[name] = failure(exc)
        print(name, failure(exc), json.dumps(reading, default=str), file=sys.stderr)


def measure(it, view, report):
    select_mode(it, "mixerPresentation"+view)
    names, filters = layout(it, view)
    with point(it, view+".layout"):
        check_layout(view, names, filters)
        report(view+".layout", dict(strips=len(names), filters=filters))
    tracks = it.read_tracks()
    choose = selection_reader(it, view, names, tracks)
    pairs = {}
    with point(it, view+".pairs"):
        pair_walk(tracks, names, choose, require_duplicate="duplicate" not in it.errors, pairs=pairs)
        report(view+".pairs", pairs)
    if view+".pairs" in it.errors:
        # Establish only the requested routing track from a distinct anchor.
        with point(it, view+".anchor"):
            first, second = (names.index(n) for n in tracks[:2] if names.count(n) == 1)
            require(choose(first) == [0] and choose(second) == [1], "no routing anchor")
            pairs[1] = second

    import objc
    from Foundation import NSBundle

    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    window = owned(it)
    if it.front() != it.L.LOGIC_BUNDLE or it.get(it.app(), "AXMainWindow") != window:
        raise RuntimeError("expected the specified project frontmost")
    mixer, = it.project_mixers(window)
    headers = it.headers()
    pane = it.pane("listEditors")
    if pane is None:
        raise RuntimeError("List Editors state unavailable")

    def strips():
        return [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]

    def axes():
        # Mirror mixerViewportPosition. Native bars can be absent from AXChildren.
        x, y, w, h = it.ax.frame(mixer)
        a, b, c, d = it.ax.frame(window)
        left, top, right, bottom = max(a, x), max(b, y), min(a+c, x+w), min(b+d, y+h)
        for px, py in [((left+right)/2, bottom-7), (right-7, (top+bottom)/2)]:
            status, hit = api["AXUIElementCopyElementAtPosition"](it.app(), px, py, None)
            for _ in range(5):
                if status or hit is None or hit == window:
                    break
                if it.get(hit, "AXRole") == "AXScrollBar":
                    yield hit
                    break
                hit = it.get(hit, "AXParent")

    def bars():
        return [e for e, _ in it.ax.walk(window, 32) if it.get(e, "AXRole") == "AXScrollBar"]

    def sample(controls, full=False):
        rows = strips()
        selected = it.get(mixer, "AXSelectedChildren") or []
        frame = it.ax.frame
        return dict(headers=[i for i, e in enumerate(headers) if it.get(e, "AXSelected") == 1],
                    child=[rows.index(e) if e in rows else -1 for e in selected],
                    selected_frames=[frame(e) for e in selected],
                    viewport=frame(mixer), first=frame(rows[0]) if rows else None,
                    axes=[(frame(e), it.get(e, "AXValue")) for e in axes()],
                    scroll=[(frame(e), it.get(e, "AXValue"), it.get(e, "AXEnabled")) for e in controls],
                    frames=[frame(e) for e in rows] if full else None)

    with ThreadPoolExecutor(max_workers=1) as pool, (it.out / "viewport.jsonl").open("a") as log:
        for run in range(2):
            with point(it, view+f".inspect{run+1}"):
                owned(it)
                controls = bars()
                before = sample(controls, True)
                mode = modes(it)[0]
                lists = it.get(pane, "AXValue")
                focus = it.get(it.app(), "AXFocusedUIElement")
                if len(before["headers"]) != 1 or len(before["child"]) != 1 or -1 in before["child"]:
                    raise RuntimeError("singleton selection required")
                start = time.monotonic()

                def emit(**fields):
                    print(json.dumps(dict(run=run, seconds=time.monotonic()-start, **fields)), file=log, flush=True)

                original_regions = region_selection(it)
                emit(before=before, mode=mode, lists=lists, regions=original_regions)
                call = pool.submit(it.call, "project.inspect_session", {"allow_ui_navigation": True})
                try:
                    while not call.done():
                        emit(sample=sample(controls))
                        time.sleep(.025)
                except TimeoutError:
                    it.server.terminate()
                    raise
                except Exception:
                    # Never overlap the next inspection with an unfinished call.
                    call.result()
                    raise
                reply, refused = call.result()
                time.sleep(.3)
                owned(it)
                final_controls = bars()
                after = sample(final_controls, True)
                restored = (controls == final_controls and before == after and mode == modes(it)[0] and lists == it.get(pane, "AXValue")
                            and focus == it.get(it.app(), "AXFocusedUIElement") and headers == it.headers())
                final_regions = region_selection(it)
                restored = restored and original_regions == final_regions
                emit(after=after, restored=restored, refused=refused, error=reply.get("error"),
                     regions=final_regions, effects=reply.get("ui_effects"))
                require(layout(it, view) == (names, filters), "layout changed")
                summary = verify(reply, names, pairs)
                require(mode == "mixerPresentation"+view and restored and not refused,
                        f"{view} restored={restored} error={reply.get('error')} {summary}")
                emit(**summary)
                report(view+f".inspect{run+1}", summary)
    if view == "All":
        # Bus writes require every potential receiver exposed. Measure
        # the folded census first, then establish a fresh routing baseline.
        if "Probe track 3" not in tracks and "Probe track 4" not in tracks:
            verify_folder(it, leave_open=True)
        it.show_bus_receivers()
        names, filters = layout(it, view)
        check_layout(view, names, filters)
        mixer, = it.project_mixers(owned(it))
        headers = it.headers()
        pane = it.pane("listEditors")
        tracks = it.read_tracks()
        require(tracks[:2] == [it.names["track0"], it.names["track1"]] and pane is not None,
                f"routing rail changed: {tracks}")
        choose = selection_reader(it, view, names, tracks)
        first, second = (names.index(n) for n in tracks[:2] if names.count(n) == 1)
        require(choose(second) == [1] and choose(first) == [0], "routing selection failed")
        def state():
            owned(it)
            reading = sample(bars(), True)
            require(reading["headers"] == [0] and reading["child"] == [first], f"routing anchor moved: {reading}")
            return modes(it)[0], reading, it.get(pane, "AXValue")
        routing(it, report, state)


def require_switch(before, tracks):
    require(before["headers"] == tracks and before["strips"][:len(tracks)] == tracks
            and tracks[2] and before["strips"].count(tracks[2]) == 1
            and [a["index"] for a in before["arrows"]] == [2]
            and [b["index"] for b in before["switches"]] == [2],
            "no unique Mixer switch for folded folder")


def require_expansion(after, expected):
    require(after["status"] == 0 and after["headers"] == expected, f"folder expansion failed: {after}")


def verify_folder(it, prior_routes=None, *, leave_open=False):
    select_mode(it, "mixerPresentationTracks")
    tracks = it.read_tracks()
    members = ["Probe track 3", "Probe track 4"]
    require(len(tracks) == (5 if prior_routes is not None else 6) and tracks[:2] == ["Probe track 1", "Probe track 2"]
            and not set(members).intersection(tracks), f"unexpected folded rail {tracks}")
    expected = tracks[:3] + members + tracks[3:]

    def snapshot(stage, **extra):
        mixer, = it.project_mixers(owned(it))
        rows = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
        names = [it.strip(e)["name"] for e in rows]
        arrows = [(i, e) for i, h in enumerate(it.headers()) for e in it.ax.children(h)
                  if it.get(e, "AXRole") == "AXDisclosureTriangle"]
        buttons = [(i, e) for i, row in enumerate(rows) for e in it.ax.children(row)
                   if it.get(e, "AXRole") == "AXButton"
                   and it.L.matches(it.get(e, "AXDescription"), "mixerTrackStackSwitch")]

        def controls(items):
            return [dict(index=i, **{k: it.get(e, k) for k in ("AXDescription", "AXValue", "AXEnabled")})
                    for i, e in items]

        reading = dict(stack=stage, headers=it.read_tracks(), strips=names, arrows=controls(arrows),
                       switches=controls(buttons), **extra)
        it.note(**reading)
        print(json.dumps(reading, ensure_ascii=False, default=str), file=sys.stderr, flush=True)
        return reading, buttons

    before, buttons = snapshot("before")
    require_switch(before, tracks)
    # Like TrackStacks.toggleDisclosure, prove the press by the resulting rail.
    status = it.ax.perform(buttons[0][1], "AXPress")
    it.note(stack="press", status=status)
    end = time.monotonic() + 3
    while time.monotonic() < end and it.read_tracks() != expected:
        time.sleep(.1)
    after, switches = snapshot("after", status=status)
    require_expansion(after, expected)
    # Two ordinary strips stay in All even with the folder folded. Return
    # to the original six headers before measuring either presentation.
    if prior_routes is not None:
        now = stack_routes(it, "expanded")
        require(len(now) == len(prior_routes)+1 and now[2]["name"] == tracks[2]
                and not now[2]["sends"] and now[:2]+now[3:] == prior_routes,
                f"residual folder changed routing: {prior_routes} -> {now}")
        after, switches = snapshot("before_refold")
    require_switch(after, expected)
    if leave_open:
        return
    status = it.ax.perform(switches[0][1], "AXPress")
    end = time.monotonic() + 3
    while time.monotonic() < end and it.read_tracks() != tracks:
        time.sleep(.1)
    folded, _ = snapshot("folded", status=status)
    require_expansion(folded, tracks)
    require_switch(folded, tracks)


def live(args, report, errors):
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="all-view-", dir=args.out)).resolve()

    class AllView(LiveMenu):
        # The 30-strip inspection and the output peer census can exceed
        # the short interruption probe timeout. The outer alarm still applies.
        def send(self, method, params, limit=300):
            return super().send(method, params, limit)

    it = AllView(args.binary, out, False)
    it.errors = errors
    it.pid = it.L.logic_pid()
    it.copy = out / FIXTURE.name
    it.pinned_document = str(it.copy)
    it.apart = False
    if not it.pid or logic("count documents") != "0":
        it.record.close()
        raise RuntimeError(f"need empty running Logic: {window_reading(it) if it.pid else 'not running'}")
    try:
        shutil.copytree(FIXTURE, it.copy)
        it.open_fixture()
        it.ax.perform(owned(it), "AXRaise")
        time.sleep(.3)
        it.set_pane("inspector", False)
        it.set_pane("mixer", True)
        select_mode(it, "mixerPresentationTracks")
        # Use the original slot census fixture, including both added tracks.
        require(len(it.read_tracks()) == 4, "expected the four-track R11 fixture")
        stack = setup(it)
        with point(it, "folder"):
            if getattr(it, "stack_mismatch", None):
                raise RuntimeError("stack creation returned created_stack_mismatch, residual folder verified independently")
            require(stack, "stack creation refused, see records.jsonl")
            it.set_pane("mixer", True)
            verify_folder(it)
            report("folder", it.read_tracks())
        tracks = it.read_tracks()
        require(tracks[:2] == ["Probe track 1", "Probe track 2"]
                and {"Probe return 1", "Probe return 2", "Probe return 3"} <= set(it.read_strip_names()),
                f"fixture incomplete: {tracks}")
        it.names.update(track0=tracks[0], track1=tracks[1])
        report("fixture", tracks)
        with point(it, "duplicate"):
            # Use an ordinary header outside the folder. Its members can be
            # visible while their Mixer selection still belongs to the stack.
            index = tracks.index("Probe track 6")
            require(index < len(tracks) and tracks.count(tracks[index]) == 1, "ambiguous duplicate target")
            def selection(stage):
                mixer, = it.project_mixers(owned(it))
                rows = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
                selected = it.get(mixer, "AXSelectedChildren")
                it.note(rename=stage, target=index, headers=it.read_tracks_selected(),
                        strips=None if selected is None else [rows.index(e) if e in rows else -1 for e in selected])

            from probe_slot_kinds import select_fixture_track
            select_fixture_track(it, index)
            selection("before")
            receipt, refused = it.call("tracks.rename", {"index": index, "name": "Probe return 3"})
            selection("after")
            require(not refused and it.read_tracks() == tracks[:index] + ["Probe return 3"] + tracks[index+1:]
                    and it.read_strip_names().count("Probe return 3") == 2, f"duplicate label not observed: {receipt}")
            report("duplicate", index)
        for view in ("Tracks", "All"):
            with point(it, view):
                measure(it, view, report)
    except Exception as exc:
        reading = window_reading(it)
        print(failure(exc), json.dumps(reading, ensure_ascii=False, default=str), file=sys.stderr)
        it.note(error=failure(exc), window=reading)
        raise
    finally:
        signal.alarm(30)
        try:
            it.finish()
            if it.copy.exists():
                shutil.rmtree(it.copy)
        except Exception as exc:
            print(failure(exc), json.dumps(window_reading(it), ensure_ascii=False, default=str), file=sys.stderr)
            raise
        report("cleanup", "closed")


def check(report):
    slow = dict(ms=995, strips=[5], headers=[5])
    assert not sample_complete(0, False, [slow])
    assert sample_complete(0, True, [slow, slow])
    assert sample_complete(0, False, [slow, dict(slow, headers=[4])])
    folded = ["Probe track 1", "Probe track 2", "Sub 1", "Logic Pro Virtual Out 1"]
    expanded = folded[:3] + ["Probe track 3", "Probe track 4"] + folded[3:]
    before = dict(headers=folded, strips=folded + ["Aux"], arrows=[dict(index=2)],
                  switches=[dict(index=2, AXEnabled=1)])
    require_switch(before, folded)
    require_switch(dict(before, switches=[dict(index=2, AXEnabled=False)]), folded)
    require_expansion(dict(headers=expanded, status=0), expanded)
    for invalid in (lambda: require_switch(dict(before, switches=before["switches"] * 2), folded),
                    lambda: require_switch(dict(before, strips=folded[::-1]), folded),
                    lambda: require_expansion(dict(headers=folded, status=0), expanded),
                    lambda: require_expansion(dict(headers=expanded, status=-25205), expanded)):
        try:
            invalid()
        except RuntimeError as exc:
            assert "probe_2012_all_view.py:" in failure(exc)
            continue
        raise AssertionError("accepted unverified disclosure")
    report("folder", "verified switch and member order")

    # The return at 1 retains the last track. The identically labelled
    # strip at 3 selects header 2, even when approached from another header.
    selected = [0]
    def choose(j):
        if j != 1:
            selected[:] = [{0: 1, 2: 0, 3: 2}[j]]
        return selected.copy()

    duplicate = "Probe return 3"
    assert pair_walk(["A", "B", duplicate], ["B", duplicate, "A", duplicate], choose) == {0: 2, 1: 0, 2: 3}
    assert selected == [1]
    check_layout("Tracks", ["ordinary"] * 11, [1]*8)
    assert pair_walk(["A", "B", duplicate], ["B", duplicate, "A", duplicate, "Virtual Out"],
                     lambda j: None if j == 4 else choose(j)) == {0: 2, 1: 0, 2: 3}
    partial = {}
    try:
        pair_walk(["A", "B", duplicate, "Virtual Out"], ["B", duplicate, "A", duplicate, "Virtual Out"],
                  lambda j: None if j == 4 else choose(j), pairs=partial)
    except RuntimeError:
        assert partial == {0: 2, 1: 0, 2: 3}
    else:
        raise AssertionError("accepted unavailable candidate")
    rows = [dict(strip_index=i, name=n, mixer_strip_ref=str(i)) for i, n in enumerate(["Aux", "Aux", "Audio"])]
    binding = dict(track_index=1, mixer_strip_ref="2")
    reply = dict(strips=dict(rows=rows), associations=dict(rows=[binding]))
    names = [r["name"] for r in rows]
    report("reordered", verify(reply, names, {1: 2}))
    for row, key, value in [(binding, "mixer_strip_ref", "0"), (rows[0], "mixer_strip_ref", None),
                            (rows[1], "mixer_strip_ref", "0"), (rows[2], "name", "Aux")]:
        old, row[key] = row[key], value
        try:
            verify(reply, names, {1: 2})
        except RuntimeError:
            pass
        else:
            raise AssertionError("accepted invalid population")
        row[key] = old
    rows[0].update(mixer_strip_ref=None, reason="physical_binding_nonunique")
    assert verify(reply, names, {1: 2})["refusals"] == [(0, "physical_binding_nonunique")]
    rows[0].update(mixer_strip_ref="0", reason=None)
    report("refusals", "rejected wrong pair, missing/duplicate ref and moved name")

    class Fake:
        def regions(self):
            return ["region"]

        def get(self, item, key):
            assert key == "AXSelected"
            return 1

        def region_details(self, items):
            return [["MIDI", "bar 1"]]

        sends = [[dict(kind="bus", number=3), False]]
        output = dict(kind="stereo_output")
        count = 0

        def match_bus_format(self, index, bus):
            assert index == 1 and bus == dict(kind="bus", number=1)

        def reference(self, index):
            self.count += 1
            return str(self.count)

        def send_ordinal(self):
            return 2

        def read_strip(self, index, field):
            if index:
                return getattr(self, field)
            return dict(kind="stereo_output") if field == "output" else [[dict(kind="bus", number=1), False]]

        def call(self, op, params):
            assert params["target_ref"] == str(self.count)
            new = params["destination"]
            if "send" in op:
                assert params["ordinal"] == 2 and params["replace_existing"]
                assert params["expected_current"] == self.sends[0][0]
                assert new == dict(kind="bus", number=1 if self.count == 3 else 3)
                self.sends = [[new, False]]
            else:
                self.output = new
            return dict(after=new, state="A", verified=True), False

    class Lying(Fake):
        def call(self, op, params):
            return dict(after=params["destination"]), False

    try:
        routing(Lying(), report, lambda: True)
    except RuntimeError as exc:
        assert "AX=" in str(exc)
    else:
        raise AssertionError("accepted unchanged slot")
    class RegionLoss(Fake):
        def get(self, item, key):
            return int(self.count == 0)

    class Spill(Fake):
        selected_output = dict(kind="stereo_output")

        def read_strip(self, index, field):
            return self.selected_output if not index and field == "output" else super().read_strip(index, field)

        def call(self, op, params):
            self.selected_output = params["destination"]
            return super().call(op, params)

    class Unverified(Fake):
        def call(self, op, params):
            body, _ = super().call(op, params)
            return dict(body, state="B", verified=False, success=True), False

    for invalid in (lambda: verify(reply, names, {0: 0, 1: 2}),
                    lambda: check_layout("Tracks", ["Probe return 3"]*2 + ["x"]*7, [1]*8),
                    lambda: check_layout("All", ["Probe return 3"]*2 + ["x"]*28, [1]*7+[0]),
                    lambda: routing(RegionLoss(), lambda *_: None, lambda: True),
                    lambda: routing(Spill(), lambda *_: None, lambda: True),
                    lambda: routing(Unverified(), report, lambda: True)):
        try:
            invalid()
        except RuntimeError:
            continue
        raise AssertionError("accepted incomplete live proof")
    fake = Fake()
    routing(fake, report, lambda: True)
    assert fake.count == 4 and fake.output == Fake.output and fake.sends == Fake.sends


def timeout(*_):
    raise TimeoutError("probe time budget exhausted")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if not args.check and not (args.binary and args.out):
        parser.error("need --binary and --out")
    points = (["folder", "reordered", "refusals"] if args.check else
              ["fixture", "folder", "duplicate", "Tracks.layout", "Tracks.pairs", "Tracks.inspect1", "Tracks.inspect2",
               "All.layout", "All.pairs", "All.inspect1", "All.inspect2"])
    points += ["set_output_verified.write", "set_output_verified.restore",
               "set_send_output_verified.write", "set_send_output_verified.restore", "All.routing_ui"]
    if not args.check:
        points.append("cleanup")
    passed = set()
    errors = {}

    def report(point, detail):
        passed.add(point)
        print("PASS", point, json.dumps(detail), flush=True)

    total = len(points)
    try:
        if args.check:
            check(report)
        else:
            signal.signal(signal.SIGALRM, timeout)
            signal.alarm(560)
            live(args, report, errors)
    except Exception as exc:
        errors["fatal"] = failure(exc)
    finally:
        signal.alarm(0)
    for name in points:
        if name not in passed:
            group = name.partition(".")[0]
            reason = errors.get(name) or errors.get(group) or errors.get("fatal")
            if not reason and group.startswith("set_"):
                reason = errors.get("All")
            print("FAIL", name, reason or "precondition failed")
    print(f"RESULT {len(passed)}/{total}")
    return int(len(passed) != total)


if __name__ == "__main__":
    raise SystemExit(main())
