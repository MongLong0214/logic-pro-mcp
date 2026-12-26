#!/usr/bin/env python3
"""Under LIVE.lock, with no documents open. Repeat in en-US and ko-KR.

Measure the folder splice on a disposable R11 copy. Check the
return trip before requesting one summing stack on the disposable copy.
"""
import argparse
import json
import re
import shutil
import signal
import subprocess
from pathlib import Path

from probe_slot_kinds import area, owned, require, select_mode
from recipe_runner import FIXTURE, Live


def observe_legend(it, passed):
    def sample(stage):
        groups = []
        for node, _ in it.ax.walk(owned(it), 12):
            if it.get(node, "AXRole") != "AXGroup":
                continue
            children = it.ax.children(node)
            if any(it.get(c, "AXRole") == "AXCheckBox" and
                   (it.get(c, "AXDescription") or "").split("   ")[0] in
                   ("Show/Hide Global Tracks", "글로벌 트랙 보기/가리기") for c in children):
                groups.append(children)
        controls, = groups
        facts = [dict(role=it.get(c, "AXRole"), description=it.get(c, "AXDescription"),
                      value=it.get(c, "AXValue")) for c in controls]
        it.note(legend=stage, controls=facts)
        print("LEGEND", stage, json.dumps(facts, ensure_ascii=False, default=str), flush=True)
        return [c["value"] for c in facts if c["role"] == "AXCheckBox"
                and it.L.matches((c["description"] or "").split("   ")[0], "trackHiddenViewControl")]

    require(sample("initial") == [], "fixture already has hidden tracks")
    before = it.read_tracks()
    selected, = it.read_tracks_selected()
    require(len(before) == 4 and it.get(it.pane("play"), "AXValue") == 0, "expected stopped R11")
    track, = [c for c in it.ax.children(it.get(it.app(), "AXMenuBar"))
              if it.L.matches(it.get(c, "AXTitle"), "trackMenuBar")]
    hide, = [c for menu in it.ax.children(track) for c in it.ax.children(menu)
             if it.get(c, "AXTitle") in ("Hide/Show Selected Tracks", "선택한 트랙 가리기/보기")]
    owned(it)
    require(it.get(hide, "AXEnabled") and it.read_tracks_selected() == [selected], "selection changed")
    it.ax.perform(hide, "AXPress")
    expected = before[:selected] + before[selected+1:]
    observed = it.settle("tracks", lambda names: names == expected)
    require(sample("after-hide-selected") == [0] and observed == expected,
            f"unexpected hidden-track state {observed}")
    passed.add("hidden-track-legend")


def measure(it, passed):
    def stack(**params):
        owned(it)
        require(it.get(it.pane("play"), "AXValue") == 0, "transport not stopped")
        _, refused = it.call("tracks.stack", params)
        require(not refused, f"{params} refused, AX tracks {it.read_tracks()}")

    def read_order(expected):
        owned(it)
        names = it.settle("tracks", lambda rows: rows == expected)
        it.note(expected=expected, observed=names)
        require(names == expected, f"AX order {names}, expected {expected}")

    def disclose(index, name):
        strips = [e for e in it.ax.children(area(it)) if it.get(e, "AXRole") == "AXLayoutItem"]
        strip = strips[index]
        require(it.strip(strip)["name"] == name, "stack strip changed")
        switch, = [e for e in it.ax.children(strip) if it.get(e, "AXRole") == "AXButton"
                   and it.L.matches(it.get(e, "AXDescription"), "mixerTrackStackSwitch")]
        it.ax.perform(switch, "AXPress")

    def region(owner):
        clip, = it.regions()
        lane = it.get(clip, "AXParent")
        label = it.get(lane, "AXDescription")
        matching = [h for h in it.headers() if it.get(h, "AXDescription") == label]
        require(label and matching == [owner], f"region owner changed: {label}")
        help_text = it.get(clip, "AXHelp") or ""
        bars = re.search(r"starts at\s+(\d+)\s+bars?\s+and ends at\s+(\d+)\s+bars?\b"
                         r"|리전은\s*(\d+)\s*마디\s*에서 시작하여\s*(\d+)\s*마디\s*에서 끝", help_text, re.I)
        require(bars, f"cannot read exact region bar range: {help_text}")
        start, end = [int(n) for n in bars.groups() if n]
        require(end > start, f"invalid duration: {help_text}")
        return it.get(clip, "AXDescription"), start, end-start, help_text

    select_mode(it, "mixerPresentationTracks")
    original = it.read_tracks()
    require(len(original) == 4 and all(original) and len(set(original)) == 4,
            f"expected the four R11 tracks: {original}")
    headers = it.headers()
    baseline = region(headers[3])
    strips = it.strips()
    require([s["name"] for s in strips[:4]] == original, "Mixer mapping unavailable")
    require(all(s["output"] for s in strips[:4]), "missing track output")
    for inverse in (False, True):
        before = it.read_tracks()
        order = [0, 1, 2, 3] if inverse else [0, 1, 3, 2]
        expected = [original[i] for i in order]
        physical = [headers[i] for i in order]
        stack(action="create", kind="folder", indices=[1, 3])
        folded = it.read_tracks()
        require(len(folded) == 3 and folded[1] and folded[1] not in before
                and folded[::2] == [before[0], before[2]], f"folded rail {folded}")
        folder = it.headers()[1]
        disclose(1, folded[1])
        read_order(expected[:1] + [folded[1]] + expected[1:])
        require(it.headers() == physical[:1] + [folder] + physical[1:], "wrong physical folder members")
        require(region(headers[3]) == baseline, "region changed while grouped")
        passed.add("L3-exact-folder-members")
        stack(action="flatten", stack_index=1)
        read_order(expected)
        require(it.headers() == physical, "physical header continuity lost")
        require(region(headers[3]) == baseline, "moved region changed")
        actual = it.strips()
        it.note(strips=actual)
        require(actual == [strips[i] for i in order] + strips[4:], "Mixer controls or routes changed")
    passed.add("folder-round-trip")
    passed.add("observed-routes-and-regions")

    stack(action="create", kind="summing", indices=[0, 1])
    names = it.read_tracks()
    actual = it.strips()
    it.note(summing=actual, tracks=names)
    require(names[1:] == original and len(actual) == len(strips)+1
            and [s["name"] for s in actual[:len(names)]] == names, f"summing population {names}")
    bus = actual[0]["input"]
    require(bus and bus.get("kind") == "bus" and actual[1]["output"] == actual[2]["output"] == bus
            and actual[0]["output"] == strips[0]["output"] == strips[1]["output"]
            and sum(s["input"] == bus for s in actual) == 1, f"unexpected bus routing {actual[:3]}")
    require(all(actual[i+1]["sends"] == strips[i]["sends"] for i in range(len(strips))),
            "sends changed during summing")
    expanded = it.headers()
    require(expanded[1:] == headers, "summing member identity lost")
    disclose(0, names[0])
    read_order(names[:1] + original[2:])
    require(it.headers() == expanded[:1] + headers[2:], "wrong summing members disappeared")
    disclose(0, names[0])
    read_order(names)
    require(it.headers() == expanded, "summing members did not return")
    passed.add("L3-one-summing-return")


def run(args, passed):
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, False)
    it.copy = out / "Order969.logicx"
    opened = False
    try:
        count = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell '
                                'application "Logic Pro" to get count of documents'],
                               check=True, capture_output=True, text=True, timeout=15)
        require(count.stdout.strip() in ("", "0"), "another project is open")
        shutil.copytree(FIXTURE, it.copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.pinned_document = str(it.copy)
        it.ready()
        owned(it)
        it.note(locale=it.locale())
        observe_legend(it, passed)
        # Discard the hide experiment. Exercise stack creation with no Hide button.
        owned(it)
        it.close_own()
        it.held = None
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        owned(it)
        it.start()
        with it.mixer_for_read():
            measure(it, passed)
    finally:
        signal.alarm(75)
        try:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(5)
        finally:
            it.record.close()
            if opened and it.read_document_count():
                owned(it)
                it.close_own()
            if it.copy.exists():
                shutil.rmtree(it.copy)
            passed.add("cleanup")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    points = ("hidden-track-legend", "L3-exact-folder-members", "L2-anchor-move", "L4-owned-inverse", "folder-round-trip",
              "observed-routes-and-regions", "L3-one-summing-return", "cleanup")
    passed = set()

    def stop(*_):
        raise TimeoutError("probe interrupted or timed out")

    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    signal.alarm(510)
    reason = "not measured"
    try:
        run(args, passed)
    except Exception as error:
        if len(passed) == len(points):
            passed.discard("cleanup")
        reason = " ".join(f"{type(error).__name__} {error}".split())
    finally:
        signal.alarm(0)
    blocked = {"L2-anchor-move": "blocked, no qualified physical anchor mover",
               "L4-owned-inverse": "blocked, folder round trip is not caller-owned compensation"}
    for point in points:
        reason_seen = blocked.get(point, reason)
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason_seen}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
