#!/usr/bin/env python3
"""Check the Chord Track and region name against Logic AX on an R11 copy."""
import argparse
import re
import shutil
import signal
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from probe_1723 import close_pinned, failure, snapshot, windows
from recipe_runner import FIXTURE, Live, read_table, unmet


def editor_buttons(it, window):
    rows = []
    pending = [(window, None, 0)]
    while pending:
        element, popover, depth = pending.pop()
        role = it.get(element, "AXRole")
        if role == "AXPopover":
            popover = element
        if popover is not None and role in ("AXButton", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXCheckBox"):
            rows.append(dict(role=role, description=it.get(element, "AXDescription"),
                             title=it.get(element, "AXTitle"), value=it.get(element, "AXValue"),
                             value_description=it.get(element, "AXValueDescription"),
                             frame=it.ax.frame(element), popover=it.ax.frame(popover)))
        if depth < 24 and role not in ("AXTable", "AXCell", "AXHelpTag", "AXMenu"):
            pending.extend((c, popover, depth+1) for c in reversed(it.ax.children(element)))
    return rows


def write_with_observation(it, params):
    window = it.window()
    with ThreadPoolExecutor(max_workers=1) as pool:
        pending = pool.submit(it.call, "edit.write_chord", params)
        last = None
        while not pending.done():
            rows = editor_buttons(it, window)
            if rows and rows != last:
                it.note(chord_target=params, editor_buttons=rows)
                last = rows
            time.sleep(.05)
        result = pending.result()
    if last is None:
        it.note(chord_target=params, editor_buttons=[])
    return result


def chord_context(it):
    return it.read_stopped_position(), it.chord_track() is not None


def chord_receipt(params, reply, rows):
    bar, beat = params["bar"], params.get("beat", 1)
    names = [name for b, t, name in rows if (b, t) == (bar, beat)]
    return (reply.get("success") is True and reply.get("verified") is True
            and type(reply.get("bar")) is int and type(reply.get("beat")) is int
            and (reply["bar"], reply["beat"]) == (bar, beat)
            and len(names) == 1 and names[0] == reply.get("observed"))


def rename_matches(target, reply, observed):
    return (reply.get("observed") == observed == reply.get("requested") == target["name"]
            and all(reply.get(k) == target[k] for k in ("track", "start_bar", "current_name")))


def region_target(it):
    region, = it.regions()
    _, y, _, h = it.ax.frame(region)
    track, = [i for i, header in enumerate(it.headers()) for _, top, _, height in [it.ax.frame(header)]
              if top <= y + h / 2 < top + height]
    help_text = it.get(region, "AXHelp") or ""
    match = re.search(r"[0-9]+", help_text)
    units = [it.labels[key] for key in ("positionBar", "positionBars")]
    if not match or not any(re.match(r"1\s*" + re.escape(word.replace("%@", "").strip()) + "(?![a-z])",
                                     help_text[match.start():], re.I)
                            for unit in units for word in [unit["canonical"], *unit["variants"]]):
        raise ValueError(help_text)
    return track, it.get(region, "AXDescription")


def measure(it, passed):
    it.learn()
    it.steps([{"use": "region"}], read_table()["states"])
    names = it.read_region_names()
    if names != [it.names["region_name"]]:
        raise RuntimeError(f"unexpected fixture regions {names}")
    track, original = region_target(it)
    if track != it.names["region_track"] or original != names[0]:
        raise RuntimeError("region target disagrees with AX")
    region = dict(track=track, start_bar=1, current_name=names[0], name="Recipe lyric")
    first = dict(bar=3, root="C", quality="major")
    second = dict(bar=3, beat=3, root="D", quality="major", bass="F#")
    change = dict(bar=3, beat=3, root="E", quality="minor")

    def check(op, params, what, expected, refuse=False):
        it.window()
        prior = chord_context(it) if what == "chords" else None
        if op == "edit.write_chord" and not refuse:
            reply, refused = write_with_observation(it, params)
        else:
            reply, refused = it.call(op, params)
        if prior is not None:
            after = chord_context(it)
            it.note(prior=prior, after=after)
            if prior != after:
                raise RuntimeError(f"playhead or visibility changed {prior} -> {after}")
        actual = it.read(what)
        it.note(expected=expected, observed=actual)
        if (actual != expected or refused != refuse or (not refuse and reply.get("state") != "A")
                or (refuse and reply.get("error") != "slot_occupied")):
            raise RuntimeError(f"{op} saw {actual}, refusal={refused}, state={reply.get('state')} "
                               f"{reply.get('hint')} {reply.get('editor_observation')}")
        if op == "edit.write_chord" and not refuse and not chord_receipt(params, reply, actual):
            raise RuntimeError(f"write_chord receipt {reply} disagrees with AX {actual}")
        return reply

    check("edit.rename_region", region, "region_names", names, True)
    passed.append("rename-consent")
    renamed = check("edit.rename_region", dict(region, replace_existing=True), "region_names", [region["name"]])
    after_track, observed = region_target(it)
    if track != after_track or not rename_matches(region, renamed, observed):
        raise RuntimeError(f"rename disagrees with AX {after_track} {observed}")
    passed.append("rename")
    if not it.edit_undo("region_names", names):
        raise RuntimeError("region name did not return")
    passed.append("restore-region")
    before = it.read_chords()
    if before:
        raise RuntimeError(f"occupied fixture {before}")
    one = [[3, 1, "c major"]]
    pair = one + [[3, 3, "d major/f sharp"]]
    check("edit.write_chord", first, "chords", one)
    passed.append("write")
    check("edit.write_chord", second, "chords", pair)
    passed.append("slash-beat")
    reply = check("edit.read_chords", {}, "chords", pair)
    if (unmet({"chord_reply": True}, pair, pair, reply)
            or [x.get("description") for x in reply["chords"]] != it.chord_members):
        raise RuntimeError("listing disagrees with AX")
    passed.append("read")
    if len(it.chord_descriptions) != 1:
        raise RuntimeError("not grouped")
    check("edit.write_chord", change, "chords", pair, True)
    passed.append("overwrite-consent")
    check("edit.write_chord", dict(change, replace_existing=True), "chords", one + [[3, 3, "e minor"]])
    if len(it.chord_descriptions) != 1:
        raise RuntimeError("group split")
    passed.append("group-replacement")
    for expected in (pair, one, before):
        if not it.edit_undo("chords", expected, limit=8):
            raise RuntimeError(f"undo did not restore {expected}")
    passed.append("restore-chords")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    points = "rename-consent rename restore-region write slash-beat read overwrite-consent group-replacement restore-chords cleanup".split()
    passed, reason = [], ""

    def timeout(*_):
        raise TimeoutError("probe timed out")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(490)
    try:
        out.mkdir(parents=True)
        it = Live(args.binary, out, False)
        it.copy = out / "Chords.logicx"
        opened = False
        try:
            if it.read_logic_running() and it.osa("get count of documents") != "0":
                raise RuntimeError("another project is open")
            shutil.copytree(FIXTURE, it.copy)
            it.pinned_document = str(it.copy)
            opened = True
            subprocess.run(["open", "-b", "com.apple.logic10", str(it.copy)], check=True, timeout=30)
            it.bring("com.apple.logic10")
            it.ready()
            it.note(locale=it.locale(), version=it.read_logic_version())
            it.start()
            original = it.overlays()
            try:
                measure(it, passed)
            except Exception as exc:
                try:
                    seen = snapshot(it, windows(it))
                    it.note(error=failure(exc), failed_windows=seen)
                except Exception as diagnostic:
                    seen = failure(diagnostic)
                raise RuntimeError(f"{failure(exc)} windows={seen}") from exc
            finally:
                it.cleanup(original)
        finally:
            signal.alarm(85)
            try:
                if it.server:
                    it.server.stdin.close()
                    it.server.wait(15)
            finally:
                it.record.close()
                if opened:
                    if it.read_document_count() == 1 and it.osa("get path of front document") == str(it.copy):
                        it.pinned_document = str(it.copy)
                        close_pinned(it, it.copy)
                    if it.osa("get count of documents") != "0":
                        raise RuntimeError("cannot establish copy ownership")
                    shutil.rmtree(it.copy)
                    passed.append("cleanup")
    except Exception as exc:
        reason = failure(exc)
    finally:
        signal.alarm(0)
    for point in points:
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
