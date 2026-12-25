#!/usr/bin/env python3
"""Measure one tempo control on an open disposable copy. Discard it unsaved.

Open the separate Tempo List beside Arrange. The only event must be 120 BPM at
bar one, optionally followed by another 120 BPM event at bar five. The last
event is the target. Use a fresh copy for each control. No automatic retries.
"""
import ctypes
import time
import json
import pathlib
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge, exclusive
from logic_live_ax import matches

FILE_SCHEME = "file"


def only(elements):
    result = list(elements)
    if len(result) != 1:
        raise RuntimeError(f"Expected a unique element, found {len(result)}")
    return result[0]


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def measure(ax, path):
    with exclusive.claim("tempo control measurement", timeout_s=0, record={}) as held:
        require(held, "Exclusive live lane unavailable")
        return _measure(ax, path)


def _measure(ax, path):
    def value(item, key):
        read = ax.value(item, key)
        require(read["status"] in (cfbridge.AX_SUCCESS, *cfbridge.AX_ANSWERS), f"Unreadable {key}")
        return read["value"]

    def children(item, key="AXChildren"):
        actual = ax.elements(item, key)
        require(actual["status"] == 0 and actual["elements"] is not None, f"Unreadable {key}")
        return actual["elements"]

    def walk(item, depth=0):
        require(depth < 24, "Tree exceeds observation depth")
        yield item
        role = value(item, "AXRole")
        require(role and role not in ("AXSheet", "AXDialog"), "Unknown role or modal window")
        require(value(item, "AXSubrole") not in ("AXDialog", "AXSystemDialog"), "Modal subrole")
        read = ax.elements(item, "AXChildren")
        if read["status"] in cfbridge.AX_ANSWERS:
            require(role not in ("AXWindow", "AXGroup", "AXSplitGroup", "AXScrollArea"), "Missing subtree")
            return
        require(read["status"] == 0 and read["elements"] is not None, "Tree traversal failed")
        for child in read["elements"]:
            yield from walk(child, depth + 1)

    def owned(window):
        doc = urllib.parse.urlsplit(value(window, "AXDocument") or "")
        return (doc.scheme == FILE_SCHEME and doc.netloc in ("", "localhost") and not doc.query
                and not doc.fragment and urllib.parse.unquote(doc.path).rstrip("/") == str(path))

    def windows():
        return [w for w in children(ax.app, "AXWindows") if value(w, "AXRole") != "AXHelpTag"]

    require(len(sys.argv) == 4 and sys.argv[2] == "--disposable", "Explicit disposable copy required")
    control = sys.argv[3]
    group_control = "group"  # CLI selector
    require(control in [group_control, *map(str, range(7))], "Expected group or slider index 0 to 6")
    pair = windows()
    require(len(pair) == 2, "Expected Arrange and the Tempo List")

    def clear(window):
        sheets = ax.elements(window, "AXSheets")
        if sheets["status"] == cfbridge.AX_SUCCESS:
            require(sheets["elements"] == [], "Sheet present or unreadable")
        else:
            require(sheets["status"] in cfbridge.AX_ANSWERS, "Sheet query failed")
        # AXSheets can be unsupported even while a sheet is visible.
        for _ in walk(window):
            pass
        return value(window, "AXRole") == "AXWindow" and value(window, "AXModal") is False

    def guard():
        current = windows()
        require(len(current) == 2 and not ax.same(*current)
                and all(owned(w) and any(ax.same(w, p) for p in pair)
                        and clear(w) for w in current) and value(ax.app, "AXFrontmost"),
                "Project or foreground context changed")

    guard()
    def candidate(w):
        nodes = list(walk(w))
        tables = [e for e in nodes if value(e, "AXRole") == "AXTable"]
        if len(tables) != 1:
            return False
        rows = children(tables[0], "AXRows")
        return (len(rows) in (1, 2) and all(len(children(row)) == 3 for row in rows)
                and any(value(e, "AXRole") == "AXStaticText"
                        and matches(value(e, "AXDescription"), "tempoListNumberOfItemsLabel") for e in nodes))

    tempo = only(w for w in pair if candidate(w))

    def read():
        nodes = list(walk(tempo))
        table = only(e for e in nodes if value(e, "AXRole") == "AXTable")
        count = only(value(e, "AXValue") for e in nodes if value(e, "AXRole") == "AXStaticText"
                     and matches(value(e, "AXDescription"), "tempoListNumberOfItemsLabel"))
        rows = children(table, "AXRows")
        require(len(rows) in (1, 2) and int(count.split()[0].split("개")[0]) == len(rows),
                "Unexpected row count")
        events = []
        for row in rows:
            position, group, timecode = [only(children(c)) for c in children(row) if value(c, "AXRole") == "AXCell"]
            events.append([value(position, "AXDescription").strip(), float(value(group, "AXDescription")),
                           value(timecode, "AXDescription")])
        return events, group

    def bind(expected):
        first, _ = read()
        second, group = read()
        require(first == second == expected, "Map changed")
        sliders = children(group)
        require(value(group, "AXRole") == "AXGroup" and len(sliders) == 7
                and all(value(s, "AXRole") == "AXSlider" and value(s, "AXDescription") == f"Segment {i}"
                        for i, s in enumerate(sliders)), "Unexpected tempo control")
        return group, sliders

    def step(expected, action):
        guard()
        group, sliders = bind(expected)
        guard()
        # The traversal outlasts the first binding. Dispatch only to that control, bound again.
        again, current = bind(expected)
        require(ax.same(group, again) and all(map(ax.same, sliders, current)), "Tempo control changed")
        start = time.monotonic()
        if control == group_control:
            number = ax.cf.CFNumberCreate
            number.restype = ctypes.c_void_p
            number.argtypes = (ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p)
            setter = ax.ax.AXUIElementSetAttributeValue
            setter.argtypes = (ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)
            attr = cfbridge.cfstring("AXValue")
            ref = number(None, 13, ctypes.byref(ctypes.c_double(119)))
            try:
                status = setter(group, attr, ref)
            finally:
                ax.cf.CFRelease(attr)
                ax.cf.CFRelease(ref)
        else:
            status = ax.perform(sliders[int(control)], action)
        pairs = []
        for _ in range(9 if control == group_control else 2):
            guard()
            left, right = read()[0], read()[0]
            pairs.append([round((time.monotonic() - start) * 1000, 2), left, right])
            time.sleep(0.12)
        return {"action": action, "status": status, "pairs": pairs}

    baseline = read()[0]
    require(baseline == [["1 1 1 1", 120, "01:00:00:00.00"],
                         ["5 1 1 1", 120, "01:00:08:00.00"]][:len(baseline)], "Wrong fixture")
    result = {"control": control, "before": baseline}
    if control == group_control:
        result["setter"] = step(baseline, "AXValue")
        return result
    forward = step(baseline, "AXDecrement")
    result["forward"] = forward
    expected = [row[:] for row in baseline]
    expected[-1][1] = [110, 110, 110, 119, 119.9, 119.99, 119.999][int(control)]
    if forward["status"] == 0 and all(a == b == expected for _, a, b in forward["pairs"]):
        result["inverse"] = step(expected, "AXIncrement")
        result["restored"] = all(a == b == baseline for _, a, b in result["inverse"]["pairs"])
    return result


if __name__ == "__main__":
    from AppKit import NSRunningApplication

    project = pathlib.Path(sys.argv[1]).resolve(strict=True)
    require(project.is_dir() and project.suffix == ".logicx", "Expected a saved project copy")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"))
    client = cfbridge.AX(app.processIdentifier())
    try:
        print(json.dumps(measure(client, project), indent=2))
    finally:
        client.close()
