#!/usr/bin/env python3
"""Under LIVE.lock, with Logic running and all documents closed. Reopen before every command."""
import argparse
import shutil
import signal
import subprocess
import time
from pathlib import Path

from probe_1586 import Results, describe
from recipe_runner import Live, label_matches
from session_fixture import copy as copy_session, owned, require

COMMANDS = ("select", "rename", "stack-rename", "mute", "solo", "arm")
LABELS = {"mute": ("MuteButton",), "solo": ("SoloButton",),
          "arm": ("RecordEnableCheckbox", "RecordButton", "RecordEnableRecording")}


def no_focus(it, window):
    app = it.app()
    for _ in range(2):
        status, element = it.ax.f["AXUIElementCopyAttributeValue"](app, "AXFocusedUIElement", None)
        main = it.get(app, "AXMainWindow")
        focused = it.get(app, "AXFocusedWindow")
        it.note(focus_status=status, main_project=main == window, focused_project=focused == window)
        require(status == -25212 and element is None and window == main == focused,
                f"expected no focus, saw {status}, main={main == window}, focused={focused == window}")


def read(it, op):
    names = it.read_tracks()
    if op == "select":
        return names, it.read_tracks_selected()
    if op == "rename":
        return names, names
    values = []
    for row in it.headers():
        matches = [it.get(child, "AXValue") for child in it.ax.children(row)
                   if it.get(child, "AXRole") == "AXCheckBox" and any(
                       label_matches(it.get(child, "AXDescription") or "", it.labels["track" + label])
                       for label in LABELS[op])]
        if len(matches) > 1:
            raise RuntimeError(f"ambiguous {op} control")
        values.append(matches[0] if matches else None)
    return names, values


def stopped(it, phase):
    states = {key: it.get(it.pane(key), "AXValue") for key in ("play", "record")}
    it.note(phase=phase, transport=states)
    require(states == {"play": 0, "record": 0}, f"{phase} transport active or unread {states}")


def expanded(it, index):
    row = it.headers()[index]
    triangles = [e for e in it.ax.children(row) if it.get(e, "AXRole") == "AXDisclosureTriangle"]
    require(len(triangles) == 1 and it.get(triangles[0], "AXValue") == 1, "stack parent not expanded")


def measure(it, info, point):
    window = owned(it)
    stopped(it, "before")
    stack = point == "stack-rename"
    op = "rename" if stack else point
    names, values = read(it, op)
    require(names == info["visible"], f"unexpected rail {names}")
    if stack:
        parent = info["stacks"][0]
        require(names.count(parent) == 1, "ambiguous stack parent")
        index = names.index(parent)
        expanded(it, index)
        rows = info["rows"]
        start, = [i for i, row in enumerate(rows) if row["name"] == parent]
        members = []
        for row in rows[start+1:]:
            if row["depth"] <= rows[start]["depth"]:
                break
            members.append(row["name"])
        require(members and names[index+1:index+1+len(members)] == members,
                f"expected expanded members {members}, saw {names}")
    else:
        index = next(names.index(name) for name in (info["source"], info["peer"])
                     if names.count(name) == 1 and (op != "select" or names.index(name) not in values))
    params = dict(index=index)
    expected = values.copy()
    if op == "select":
        expected = [index]
    elif op == "rename":
        params["name"] = expected[index] = "No Focus Probe"
        require(expected[index] not in names, "probe name already used")
    else:
        require(len(values) == len(names) and values[index] in (0, 1), f"unreadable {op} {values}")
        params["enabled"] = expected[index] = not values[index]
    it.note(command=point, before_ax=(names, values), target=index)
    no_focus(it, window)
    reply, refused = it.call("tracks." + op, params)
    stopped(it, "after call")
    deadline = time.monotonic() + 4
    while True:
        after = read(it, op)
        if after == (expected if op == "rename" else names, expected) or time.monotonic() >= deadline:
            break
        time.sleep(.1)
    it.note(command=point, after_ax=after)
    require(owned(it) == window and after == (expected if op == "rename" else names, expected),
            f"{op} expected {expected}, AX saw {after}, reply {reply}")
    if stack:
        expanded(it, index)
        status, focus = it.ax.f["AXUIElementCopyAttributeValue"](it.app(), "AXFocusedUIElement", None)
        require((status == -25212 and focus is None) or
                (status == 0 and focus is not None and it.get(focus, "AXRole") not in (None, "AXTextField", "AXTextArea")),
                "stack editor still active or unreadable")
        require(it.read_tracks() == expected, "parent rename did not persist or member names changed")
    stopped(it, "after readback")
    require(not refused and reply.get("state") == "A", f"AX changed but command failed {reply}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True, type=Path)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--session", type=Path)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary.resolve(strict=True), out, False)
    passed, reason = Results(), "not reached"

    def timeout(*_):
        raise TimeoutError("probe deadline")

    signal.signal(signal.SIGALRM, timeout)
    signal.signal(signal.SIGTERM, timeout)
    signal.alarm(510)
    folder = out / "fixture"
    try:
        require(it.L.logic_pid() and it.read_document_count() == 0, "need Logic with no documents")
        it.copy, info = copy_session(folder, args.session)
        require(info["target_tracks"] == 32, "expected 32-track session")
        it.pinned_document = str(it.copy)
        it.start()
        for op in COMMANDS:
            it.held = None
            subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
            it.ready()
            with passed.point(it, op):
                measure(it, info, op)
            it.close_own()
    except (Exception, KeyboardInterrupt) as error:
        reason = describe(error)
    finally:
        signal.alarm(65)
        try:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(5)
            if it.copy:
                it.close_own()
            if folder.is_dir():
                shutil.rmtree(folder)
            passed.add("cleanup")
        except Exception as error:
            passed.failures["cleanup"] = describe(error)
        finally:
            it.record.close()
            signal.alarm(0)
    points = (*COMMANDS, "cleanup")
    for point in points:
        detail = " ".join(passed.failures.get(point, reason).split())
        print(f"PASS {point}" if point in passed else f"FAIL {point} {detail}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(set(points) != passed)


if __name__ == "__main__":
    raise SystemExit(main())
