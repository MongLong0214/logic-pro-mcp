#!/usr/bin/env python3
"""Check Session-stage associations on a private copy under the Logic lock."""
import argparse
import json
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time
from types import SimpleNamespace

import session_fixture as sf
from probe_2012_all_view import selection_reader
from probe_slot_kinds import modes, owned, require
from recipe_runner import Live, label_matches


def witness(names, tracks, shared, choose):
    # A retained selection is not a mapping. Revisit the same strip from
    # another independently observed header before calling it trackless.
    pairs, inert = {}, []
    anchors = [names.index(tracks[i]) for i in (0, 1) if names.count(tracks[i]) == 1]
    require(len(anchors) == 2, "missing anchors")
    current = choose(anchors[0])
    require(current == [0], f"anchor selected {current}")
    for j, label in enumerate(names):
        selected = choose(j)
        require(selected is not None and len(selected) == 1, f"strip {j} selected {selected}")
        if selected == current:
            alternate = int(current == [0])
            current = choose(anchors[alternate])
            require(current == [alternate], f"failed detour via {alternate}")
            selected = choose(j)
            if selected == current:
                inert.append((j, label))
                continue
        require(selected is not None and len(selected) == 1, f"strip {j} selected {selected}")
        i, = selected
        require(tracks[i] == label and i not in pairs, f"strip {j} {label} selected {i} {tracks[i]}")
        pairs[i] = j
        current = selected
    # The fixture knows which headers share one channel. AX only witnessed
    # the one that actually landed. Account for the other separately.
    owners = [pairs[i] for i in shared if i in pairs]
    require(len(owners) == 1, f"shared channel observations {owners}")
    return pairs, inert


def judge(reply, names, tracks, pairs, shared, reverse=False):
    rail = reply["tracks"]["rows"]
    require([(r["track_index"], r["name"]) for r in rail] == list(enumerate(tracks)), "track census changed")
    track_refs = [r.get("track_ref") for r in rail]
    require(all(isinstance(ref, str) and ref.strip() for ref in track_refs)
            and len(set(track_refs)) == len(tracks), f"invalid track references {track_refs}")
    rows = reply["strips"]["rows"]
    refs = [s.get("mixer_strip_ref") for s in rows]
    require([(s["strip_index"], s.get("name")) for s in rows] == list(enumerate(names)),
            "physical strip census changed")
    for j, ref in enumerate(refs):
        if ref is None:
            require(j not in pairs.values() and rows[j].get("reason") in
                    ("physical_binding_missing", "physical_binding_nonunique"), f"unexplained strip {rows[j]}")
        else:
            require(isinstance(ref, str) and ref.strip() and refs.count(ref) == 1, f"invalid strip {rows[j]}")
    section = reply["associations"]
    actual = {}
    for row in section.get("rows", []):
        i, ref = row["track_index"], row.get("mixer_strip_ref")
        require(i not in actual and ref and refs.count(ref) == 1 and row.get("track_ref")
                and 0 <= i < len(rail) and row["track_ref"] == rail[i].get("track_ref"), str(row))
        actual[i] = refs.index(ref)
    gaps = {g["track_index"]: g["reason"] for g in section.get("unresolved", [])}
    secondary, = set(shared) - set(pairs)
    primary, = set(shared) & set(pairs)
    require(len(gaps) == len(section.get("unresolved", [])) and set(actual).isdisjoint(gaps)
            and set(actual) | set(gaps) == set(range(len(tracks))) and all(gaps.values())
            and set(gaps) <= {secondary} and len(pairs) == len(tracks) - 1
            and all(actual.get(i) == j for i, j in pairs.items())
            and (actual.get(secondary) == pairs[primary] if reverse else
                 gaps.get(secondary) == "shared_header_selection_unverified"),
            f"AX={pairs} report={actual} unresolved={gaps}")
    return dict(pairs=actual, unresolved=gaps)


def expose_header(it, index):
    owned(it)
    if sf.header_visible(it, index):
        return
    held = it.headers()
    rail = it.get(held[index], "AXParent")
    viewport = it.get(rail, "AXParent")
    require(it.get(viewport, "AXRole") == "AXScrollArea", "missing header viewport")
    it.ax.perform(held[index], "AXScrollToVisible")
    time.sleep(.15)
    if not sf.header_visible(it, index):
        bar = it.get(viewport, "AXVerticalScrollBar")
        require(bar is not None and it.get(bar, "AXValue") is not None, "unreadable rail scroll")
        # Place the centre of the actual header at the centre of the viewport.
        _, top, _, _ = it.ax.frame(held[0])
        _, last, _, tail = it.ax.frame(held[-1])
        _, y, _, h = it.ax.frame(held[index])
        span = last + tail - top - it.ax.frame(viewport)[3]
        require(span > 0 and held == it.headers(), "invalid rail geometry")
        owned(it)
        it.ax.set(bar, "AXValue", max(0., min(1., (y + h/2 - top - it.ax.frame(viewport)[3]/2)/span)))
    sf.wait_for(lambda: sf.header_visible(it, index), "secondary shared header")
    require(it.headers() == held, "rail changed during scroll")


def inspect(it, info, view):
    key = "mixerPresentation" + view
    sf.select_mode(it, key)
    time.sleep(.5)
    window = owned(it)
    area, = it.project_mixers(window)
    tracks = it.read_tracks()
    names = it.read_strip_names()
    require(tracks == [r["name"] for r in info["rows"]] and len(tracks) == 32, str(tracks))
    shared = info["shared_indices"]
    require(len(shared) == 2 and all(info["rows"][i]["channel"] == info["shared_channel"] for i in shared),
            "unverified shared channel")
    choose = selection_reader(it, view, names, tracks)
    require(choose(names.index(tracks[0])) == [0] and choose(names.index(tracks[1])) == [1], "no anchor")

    def state():
        require(owned(it) == window and it.get(it.app(), "AXFocusedWindow") == window
                and modes(it)[0] == key and it.mixer_area() == area, "window or view changed")
        strips = sf._strips(it, area)
        focus = it.get(it.app(), "AXFocusedUIElement")
        child, = it.get(area, "AXSelectedChildren")
        require(focus is not None and len(strips) == len(names), "unreadable focus or strip census")
        regions = [it.get(e, "AXSelected") for e in it.regions()]
        require(all(flag in (0, 1) for flag in regions), f"unreadable region selection {regions}")
        return focus, dict(headers=it.read_tracks_selected(), mixer=strips.index(child),
                           regions=regions,
                           scroll=[it.get(e, "AXValue") for e, _ in it.ax.walk(window, 24)
                                   if it.get(e, "AXRole") == "AXScrollBar"],
                           strips=[it.ax.frame(e) for e in strips], rail=it.ax.frame(it.headers()[0]))

    expose_header(it, shared[1])
    before = state()
    reply, refused = it.call("project.inspect_session", {"allow_ui_navigation": True})
    time.sleep(.3)
    after = state()
    it.note(view=view, before=before[1], after=after[1], focus_restored=before[0] == after[0])
    require(before == after, f"selection, focus or scroll changed in {view}; see records.jsonl")
    require(not refused, str(reply)[:500])
    pairs, inert = witness(names, tracks, shared, choose)
    primary, = set(shared) & set(pairs)
    secondary, = set(shared) - set(pairs)
    require(choose(pairs[1]) == [1], "shared challenge anchor failed")
    held = it.headers()
    rail = it.get(held[secondary], "AXParent")
    require(owned(it) == window and it.read_tracks() == tracks and it.mixer_area() == area, "shared scope moved")
    expose_header(it, secondary)
    require(it.read_tracks_selected() == [1], "anchor changed during exposure")
    status = it.ax.set(rail, "AXSelectedChildren", [held[secondary]])
    def landing():
        time.sleep(1)
        selected = it.read_tracks_selected()
        children = it.get(area, "AXSelectedChildren")
        strips = sf._strips(it, area)
        require(owned(it) == window and held == it.headers() and it.read_strip_names() == names
                and children is not None and len(children) == 1, "shared readback lost")
        return selected, strips.index(children[0])
    selected, j = landing()
    if selected == [1] and j == pairs[1]:
        expose_header(it, secondary)
        require(held == it.headers() and it.read_tracks_selected() == [1] and owned(it) == window,
                "lost shared challenge before AXPress")
        it.note(shared_rail_status=status, shared_press=it.ax.perform(held[secondary], "AXPress"))
        selected, j = landing()
    reverse = selected == [secondary] and j == pairs[primary]
    it.note(view=view, independent_pairs=pairs, no_header_transition=inert,
            shared_header=secondary, status=status, selected=selected, selected_strip=j)
    if selected == [secondary] and j == pairs[1]:
        it.ax.set(rail, "AXSelectedChildren", [held[1]])
        selected, j = landing()
        require(selected == [1] and j == pairs[1], "header-only inverse failed")
    require(reverse or (selected == [1] and j == pairs[1]), f"unexpected shared selection {selected}/{j}")
    require(choose(before[1]["mixer"]) == before[1]["headers"], "independent walk inverse failed")
    require(state()[0] == before[0], "focus changed after independent walk")
    return judge(reply, names, tracks, pairs, shared, reverse)


CONTROLS = ("select", "rename", "mute", "solo", "arm", "arm_only")


def control_change(op, index, before, value):
    key = {"rename": "name", "arm": "armed", "arm_only": "armed"}.get(op, op)
    expected = [dict(row) for row in before]
    if op == "arm_only":
        for i, row in enumerate(expected):
            if row["armed"] is not None:
                row["armed"] = int(i == index)
    elif op != "select":
        expected[index][key] = value
    require(op == "select" or expected != before, "no observable change")
    return expected


def verify_control(command, expected, actual, immediate, reply, refused):
    require(len(actual) == len(immediate) + 2 and immediate == expected[:-2] and actual == expected
            and not refused and reply.get("state") == "A" and reply.get("verified") is not False,
            f"{command} receipt={reply} expected={expected} actual={actual}")


def hidden_control(it, info, op):
    sf.select_mode(it, "mixerPresentationTracks")
    visible = info["visible"]
    require(len(visible) == 30 and len(info["hidden"]) == 2 and it.read_tracks() == visible,
            f"need filtered Session rail, saw {it.read_tracks()}")
    # Two ordinary audio tracks beyond the hidden rows and the shared strip.
    index, peer = [visible.index(name) for name in ("Session 015", "Session 014")]
    labels = it.read_strip_names()
    require(labels.count(visible[index]) == 1 and labels.index(visible[index]) != index,
            f"need a displaced target: {labels}")
    choose = selection_reader(it, "Tracks", labels, visible)
    require(choose(labels.index(visible[0])) == [0], "failed to establish a different starting track")

    def surface(count):
        owned(it)
        require(all(it.get(it.pane(k), "AXValue") == 0 for k in ("play", "record")), "transport active or unreadable")
        snap = it.snapshot()
        rows = [{k: r.get(k) for k in ("name", "mute", "solo", "armed")} for r in snap["tracks"]]
        require(len(rows) == count and all(r[k] in (0, 1) for r in rows for k in ("mute", "solo"))
                and all(r["armed"] in (0, 1) or r["name"] in ("Session Outer", "Session Inner")
                        for r in rows), f"unreadable controls {rows}")
        return rows, snap["tracks_selected"]

    hidden = info["hidden"]
    full = [r["name"] for r in info["rows"]]

    def read(seed=False):
        rows, selected = surface(len(visible))
        names = [r["name"] for r in rows]
        expanded = iter(names)
        expected = [name if name in hidden else next(expanded) for name in full]
        sf.reveal_headers(it, expected)
        try:
            if seed:
                header = it.headers()[expected.index(hidden[0])]
                button, = [e for e in it.ax.children(header) if it.get(e, "AXRole") == "AXCheckBox"
                           and any(label_matches(it.get(e, "AXDescription") or "", it.labels["track"+key])
                                   for key in ("RecordEnableCheckbox", "RecordButton", "RecordEnableRecording"))]
                require(it.get(button, "AXValue") == 0 and it.get(button, "AXEnabled") == 1,
                        "hidden peer cannot be armed")
                owned(it)
                it.ax.perform(button, "AXPress")
                sf.wait_for(lambda: it.get(button, "AXValue") == 1, "hidden peer arm")
            all_rows, _ = surface(len(full))
            require([r["name"] for r in all_rows] == expected
                    and [r for r in all_rows if r["name"] not in hidden] == rows, "visible controls changed on reveal")
            peers = [all_rows[expected.index(name)] for name in hidden]
            it.note(hidden_peers=peers, seed=seed)
        finally:
            sf.reveal_headers(it, names, show=False)
        require(surface(len(visible)) == (rows, selected), "Hide inverse changed controls or selection")
        return rows + peers, selected

    def change(command, target, before, value=None):
        expected = control_change(command, target, before, value)
        params = dict(index=target)
        if command == "rename":
            params["name"] = value
        elif command in ("mute", "solo", "arm"):
            params["enabled"] = bool(value)
        require(read()[0] == before, "controls moved before command")
        reply, refused = it.call("tracks." + command, params)
        immediate, selected = surface(len(visible))
        it.note(control=command, before=before, visible_after=immediate, selected=selected)
        if command == "select":
            area = it.mixer_area()
            child, = it.get(area, "AXSelectedChildren")
            require(selected == [target] and sf._strips(it, area).index(child) == labels.index(visible[target]),
                    f"wrong selection {selected}")
        actual, _ = read()
        verify_control(command, expected, actual, immediate, reply, refused)
        return actual

    initial, selected = read()
    require(selected == [0] and [r["name"] for r in initial] == visible + hidden, "baseline moved")
    if op == "select":
        change(op, index, initial)
    elif op == "arm_only":
        require(not any(r["armed"] for r in initial), "expected unarmed fixture")
        armed = change("arm", peer, initial, 1)
        seeded, _ = read(seed=True)
        require(seeded == control_change("arm", len(visible), armed, 1), "hidden seed changed other tracks")
        changed = change(op, index, seeded)
        change("arm", index, changed, 0)
    else:
        key = {"rename": "name", "arm": "armed"}.get(op, op)
        old = initial[index][key]
        changed = change(op, index, initial, "Association probe" if op == "rename" else 1-old)
        change(op, index, changed, old)
    require(read()[0] == initial, "control inverse failed")
    return dict(header=index, strip=labels.index(visible[index]), hidden=info["hidden"])


def check():
    rows = [dict(name="A", mute=0, solo=0, armed=1), dict(name="B", mute=0, solo=0, armed=0)]
    for op in CONTROLS:
        changed = control_change(op, 1, rows, "C" if op == "rename" else 1)
        assert changed[0]["armed"] == int(op != "arm_only")
        assert changed[1] == dict(rows[1], **{"select": {}, "rename": {"name": "C"}, "mute": {"mute": 1},
            "solo": {"solo": 1}, "arm": {"armed": 1}, "arm_only": {"armed": 1}}[op])

    with_hidden = rows + [dict(name="Hidden", mute=0, solo=0, armed=1),
                          dict(name="Hidden 2", mute=0, solo=0, armed=0)]
    for op in CONTROLS:
        changed = control_change(op, 1, with_hidden, 1)
        assert changed[2] == dict(with_hidden[2], armed=int(op != "arm_only"))
        verify_control(op, changed, changed, changed[:2], {"state": "A"}, False)
        wrong = changed[:2] + [dict(changed[2], armed=1 if op == "arm_only" else 0), changed[3]]
        for actual in (wrong, changed[:2], changed[:3] + [dict(changed[3], mute=1)]):
            try:
                verify_control(op, changed, actual, changed[:2], {"state": "A"}, False)
            except RuntimeError:
                continue
            raise AssertionError(f"accepted hidden peer change for {op}")

    from unittest.mock import patch
    events = []
    fake = SimpleNamespace(headers=lambda: [0, 1], get=lambda _, key: "AXScrollArea" if key == "AXRole" else 0,
                           ax=SimpleNamespace(perform=lambda *args: events.append(args)))
    with patch.dict(globals(), owned=lambda _: True), patch.object(sf, "header_visible", lambda *_: bool(events)):
        expose_header(fake, 1)
        assert events == [(1, "AXScrollToVisible")]
    tracks = ["A", "B", "Shared", "Shared", "Twin", "Twin"]
    names = ["A", "B", "Shared", "Twin", "Preview", "Twin", "Out"]
    current = [0]
    def choose(j):
        if j not in (4, 6):
            current[:] = [[0, 1, 2, 5, None, 4][j]]
        return current.copy()
    pairs, inert = witness(names, tracks, [2, 3], choose)
    assert pairs == {0: 0, 1: 1, 2: 2, 4: 5, 5: 3} and inert == [(4, "Preview"), (6, "Out")]
    reply = dict(tracks=dict(rows=[dict(track_index=i, name=n, track_ref=str(i)) for i, n in enumerate(tracks)]),
                 strips=dict(rows=[dict(name=n, strip_index=j, mixer_strip_ref=str(j)) for j, n in enumerate(names)]),
                 associations=dict(rows=[dict(track_index=i, track_ref=str(i), mixer_strip_ref=str(j)) for i, j in pairs.items()]))
    reply["associations"]["unresolved"] = [dict(track_index=3, reason="shared_header_selection_unverified")]
    assert judge(reply, names, tracks, pairs, [2, 3])["pairs"] == pairs
    proven = json.loads(json.dumps(reply))
    proven["associations"]["rows"].append(dict(track_index=3, track_ref="3", mixer_strip_ref="2"))
    proven["associations"]["unresolved"] = []
    assert judge(proven, names, tracks, pairs, [2, 3], True)["pairs"][3] == 2
    def reject(bad, reverse=False):
        try:
            judge(bad, names, tracks, pairs, [2, 3], reverse)
        except RuntimeError:
            return
        raise AssertionError(f"accepted invalid references {bad}")
    reject(proven)
    reject(reply, True)
    bad = json.loads(json.dumps(reply))
    for j, _ in inert:
        del bad["strips"]["rows"][j]["mixer_strip_ref"]
    reject(bad)
    for j, _ in inert:
        bad["strips"]["rows"][j]["reason"] = "physical_binding_missing"
    assert judge(bad, names, tracks, pairs, [2, 3])["pairs"] == pairs
    for ref in ("4", ""):
        bad = json.loads(json.dumps(reply))
        for row in bad["tracks"]["rows"] + bad["associations"]["rows"]:
            if row["track_index"] == 5:
                row["track_ref"] = ref
        reject(bad)
    twins = [r for r in reply["associations"]["rows"] if tracks[r["track_index"]] == "Twin"]
    twins[0]["mixer_strip_ref"], twins[1]["mixer_strip_ref"] = twins[1]["mixer_strip_ref"], twins[0]["mixer_strip_ref"]
    try:
        judge(reply, names, tracks, pairs, [2, 3])
    except RuntimeError:
        return
    raise AssertionError("accepted reversed twin")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary")
    parser.add_argument("--out", type=Path)
    parser.add_argument("--session", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    if args.check:
        check()
        print("PASS association\nRESULT 1/1")
        return 0
    if not args.binary or not args.out:
        parser.error("need --binary and --out")
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="association-", dir=args.out))
    it = Live(args.binary, out, False)
    it.L = SimpleNamespace(**vars(it.L))
    it.L.matches = lambda text, key: bool(text) and label_matches(text, it.labels[key])
    folder = out / "fixture"
    passed = {}
    errors = {}
    def timeout(*_):
        raise TimeoutError("probe deadline")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(550)
    try:
        require(it.osa("get count of documents") == "0", "need empty Logic")
        it.copy, info = sf.copy(folder, args.session)
        it.pinned_document = str(it.copy)
        it.start()
        subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=20)
        it.bring("com.apple.logic10")
        it.ready()
        it.apart = False
        with it.mixer_for_read(), sf.report_window(it):
            if it.read_tracks() == [row["name"] for row in info["rows"]]:
                try:
                    with sf.rail_access(it):
                        sf.reveal_headers(it, info["visible"], show=False)
                except TimeoutError:
                    raise
                except Exception as exc:
                    it.note(filtered_setup=sf.unexpected(it, exc))
            for op in CONTROLS:
                try:
                    passed["tracks." + op] = hidden_control(it, info, op)
                except TimeoutError:
                    raise
                except Exception as exc:
                    errors["tracks." + op] = sf.unexpected(it, exc)
            with sf.rail_access(it):
                if it.read_tracks() == info["visible"]:
                    sf.reveal_headers(it, [r["name"] for r in info["rows"]])
            sf.prepare_mixer(it)
            for view in ("Tracks", "All"):
                try:
                    passed[view] = inspect(it, info, view)
                except TimeoutError:
                    raise
                except Exception as exc:
                    errors[view] = sf.unexpected(it, exc)
    except Exception as exc:
        errors["setup"] = sf.unexpected(it, exc)
    finally:
        signal.alarm(40)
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
            if folder.exists():
                it.osa(f"close (every document whose path is {json.dumps(str(folder / 'Session.logicx'))}) saving no")
                require(it.osa("get count of documents") == "0", "could not verify closure")
                shutil.rmtree(folder)
            passed["cleanup"] = "closed"
        except Exception as exc:
            errors["cleanup"] = sf.unexpected(it, exc)
        signal.alarm(0)
        it.record.close()
    points = ["tracks." + op for op in CONTROLS] + ["Tracks", "All", "cleanup"]
    for point in points:
        print("PASS" if point in passed else "FAIL", point, passed.get(point, errors.get(point, errors.get("setup"))))
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
