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


def judge(reply, names, tracks, pairs, shared):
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
            and (secondary in gaps or actual[secondary] == pairs[primary]),
            f"AX={pairs} report={actual} unresolved={gaps}")
    return dict(pairs=actual, unresolved=gaps)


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

    before = state()
    reply, refused = it.call("project.inspect_session", {"allow_ui_navigation": True})
    time.sleep(.3)
    after = state()
    it.note(view=view, before=before[1], after=after[1], focus_restored=before[0] == after[0])
    require(before == after, f"selection, focus or scroll changed in {view}; see records.jsonl")
    require(not refused, str(reply)[:500])
    pairs, inert = witness(names, tracks, shared, choose)
    it.note(view=view, independent_pairs=pairs, no_header_transition=inert)
    require(choose(before[1]["mixer"]) == before[1]["headers"], "independent walk inverse failed")
    require(state()[0] == before[0], "focus changed after independent walk")
    return judge(reply, names, tracks, pairs, shared)


def check():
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
    reply["associations"]["unresolved"] = [dict(track_index=3, reason="no transition")]
    assert judge(reply, names, tracks, pairs, [2, 3])["pairs"] == pairs
    def reject(bad):
        try:
            judge(bad, names, tracks, pairs, [2, 3])
        except RuntimeError:
            return
        raise AssertionError(f"accepted invalid references {bad}")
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
        with it.mixer_for_read(), sf.report_window(it):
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
    for point in ("Tracks", "All", "cleanup"):
        print("PASS" if point in passed else "FAIL", point, passed.get(point, errors.get(point, errors.get("setup"))))
    print(f"RESULT {len(passed)}/3")
    return int(len(passed) != 3)


if __name__ == "__main__":
    raise SystemExit(main())
