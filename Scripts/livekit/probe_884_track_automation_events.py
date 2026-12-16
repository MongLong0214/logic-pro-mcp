#!/usr/bin/env python3
"""Read two snapshots of an already open Track Automation Event List.

On the four-track fixture, select the fourth track and show its Volume lane
in Read mode. Open the dedicated list using the assigned key command.
This observer does not open windows, edit points or change track selection.
Use --allow-unknown-flags only to diagnose the six data columns. A partial
result cannot establish whether the events are locked or muted.
"""
import argparse
import ctypes
import json
import os
import pathlib
import re
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge as cb
from logic_live_ax import matches

FILE_SCHEME = "file"
# Require the measured Volume parameter and its corresponding columns together.
# A generic slider hint would also accept unrelated faders.
VOLUME_COLUMNS = {
    "볼륨": ["위치", "상태", "채널", "번호", "값", "길이/정보"],
    "Volume": ["Position", "Status", "Ch", "Num", "Val", "Length/Info"],
}


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def only(items, label):
    values = list(items)
    require(len(values) == 1, f"Expected one {label}, found {len(values)}")
    return values[0]


def array(answer):
    require(answer["status"] == 0 and answer["elements"] is not None, "Missing child array")
    return answer["elements"]


def owner(path, names, index):
    require(0 <= index < len(names) and names[index] and names.count(names[index]) == 1
            and path == "Track Automation Root Folder:" + names[index], "Unbound automation path")


def position(text):
    require(isinstance(text, str) and re.fullmatch(r"[0-9]+(?: +[0-9]+){3} *", text),
            "Expected four displayed position fields")
    return [int(part) for part in text.split()]


def slider(role, raw, display):
    # A fresh read after a write can carry a floating-point CFNumber
    # for the same integral quantity. Never round a fractional value.
    integral = type(raw) is int or (type(raw) is float and raw.is_integer())
    require(role == "AXSlider" and integral and display == str(int(raw)), "Slider readback disagrees")
    return int(raw)


def observe(ax, project, *, allow_unknown_flags=False):
    def value(e, key):
        answer = ax.value(e, key)
        require(answer["status"] in (cb.AX_SUCCESS, *cb.AX_ANSWERS), f"Unreadable {key}")
        return answer["value"]

    def children(e, key="AXChildren"):
        return array(ax.elements(e, key))

    def role(e):
        name = value(e, "AXRole")
        require(name and name not in ("AXSheet", "AXDialog"), "Unexpected dialog or missing role")
        return name

    def nodes(e, depth=0):
        require(depth < 24, "Unexpected subtree depth")
        yield e
        kind = role(e)
        if kind in ("AXRow", "AXCell", "AXTable"):
            return
        answer = ax.elements(e, "AXChildren")
        if answer["status"] in cb.AX_ANSWERS and kind not in ("AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup"):
            return
        for child in array(answer):
            yield from nodes(child, depth + 1)

    def package(path):
        try:
            identity = path.stat()
            resolved = path.resolve(strict=True)
            matches_package = (resolved.suffix == ".logicx" and resolved.is_dir()
                               and os.path.samestat(identity, resolved.stat()))
        except (OSError, RuntimeError, ValueError) as error:
            raise RuntimeError("Unexpected project") from error
        require(matches_package, "Unexpected project")
        return identity

    expected = package(project)

    def windows():
        result = [w for w in children(ax.app, "AXWindows") if role(w) != "AXHelpTag"]
        require(len(result) == 2, "Expected one Arrange and one list window")
        for window in result:
            url = urllib.parse.urlsplit(value(window, "AXDocument") or "")
            require(url.scheme == FILE_SCHEME and url.netloc in ("", "localhost") and not url.query
                    and not url.fragment and url.path.startswith("/"), "Unexpected project")
            document = pathlib.Path(urllib.parse.unquote(url.path, errors="strict"))
            require(os.path.samestat(package(document), expected), "Unexpected project")
        event = only((w for w in result if "Track Automation Root Folder:" in (value(w, "AXTitle") or "")),
                     "dedicated window")
        return only((w for w in result if not ax.same(w, event)), "Arrange window"), event

    def settable(e):
        attr = cb.cfstring("AXValue")
        flag = ctypes.c_ubyte()
        query = ax.ax.AXUIElementIsAttributeSettable
        query.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        try:
            require(query(e, attr, ctypes.byref(flag)) == 0, "Unreadable write capability")
            return bool(flag.value)
        finally:
            ax.cf.CFRelease(attr)

    def track_name(header):
        names = set()
        for field in nodes(header):
            if role(field) != "AXTextField":
                continue
            for key in ("AXDescription", "AXTitle", "AXValue"):
                text = value(field, key)
                if not isinstance(text, str) or not text.strip():
                    continue
                # A string zero can be a placeholder. Accept only the complete quoted
                # name, never a quotation nested inside another name or a second pair.
                if text == "0":
                    label = value(header, "AXDescription")
                    quoted_zero = r"""[^‘’“”'"]*(?:‘0’|“0”|'0'|"0")[^‘’“”'"]*"""
                    if not isinstance(label, str) or not re.fullmatch(quoted_zero, label):
                        continue
                names.add(text)
                break
        return only(names, "track name field")

    def flag(cell):
        answer = ax.elements(cell, "AXChildren")
        # On the dedicated list even a separate child-count query can
        # return kAXErrorFailure. Unknown must remain distinct from empty.
        if allow_unknown_flags and answer["status"] == -25200 and answer["elements"] is None:
            return (cell,), {"unknown": True, "status": answer["status"]}
        items = array(answer)
        if not items:
            return (cell,), None
        item = only(items, "event flag")
        raw = ax.value(item, "AXValue")
        require(role(item) == "AXCheckBox" and raw["status"] == cb.AX_SUCCESS
                and type(raw["value"]) in (int, bool) and raw["value"] in (0, 1),
                "Unreadable event checkbox")
        state = {"AXRole": "AXCheckBox", "AXValue": raw["value"]}
        for key in ("AXTitle", "AXDescription", "AXValueDescription", "AXSelected"):
            state[key] = value(item, key)
        return (cell, item), state

    def context():
        arrange, event = windows()
        rail = only((e for e in nodes(arrange) if role(e) == "AXGroup"
                     and matches(value(e, "AXDescription"), "trackHeadersDescription")), "header rail")
        headers = children(rail)
        require(len(headers) == 4 and all(role(h) == "AXLayoutItem" for h in headers), "Unexpected fixture")
        require(not any(ax.same(h, prior) for i, h in enumerate(headers) for prior in headers[:i]),
                "Repeated track header")
        names = [track_name(h) for h in headers]
        selected = only(children(rail, "AXSelectedChildren"), "selected header")
        # Numeric AX values can compare equal to Boolean selection flags.
        require(ax.same(selected, headers[3])
                and all(value(header, "AXSelected") is (index == 3) for index, header in enumerate(headers)),
                "Select track four")

        controls = children(selected)

        def control(labels):
            return only((c for c in controls if value(c, "AXDescription") in labels), "lane control")

        selector = control(("오토메이션 파라미터", "Automation Parameter"))
        mode = control(("오토메이션 모드", "Automation Mode"))
        parameter = value(selector, "AXValue")
        require(parameter in VOLUME_COLUMNS
                and matches(value(mode, "AXValue"), "automationModeRead"),
                "Expected Volume in Read mode")
        elements = list(nodes(event))
        path = only((e for e in elements if role(e) == "AXStaticText"
                     and matches(value(e, "AXHelp"), "eventListRegionPathHelp")), "region path")
        path_text = value(path, "AXValue")
        owner(path_text, names, 3)
        # Match the complete path, including names that contain a dash.
        # A stale list can retain its path while the title names another track.
        title = value(event, "AXTitle")
        require(isinstance(title, str) and title.count("Track Automation Root Folder:") == 1
                and (title == path_text or title.endswith((f" - {path_text} - Event List",
                                                          f" - {path_text} - 이벤트 목록"))),
                "Automation window and path disagree")
        table = only((e for e in elements if role(e) == "AXTable"), "event table")
        header = ax.copy(table, "AXHeader")[1]
        require(header, "Missing header")
        titles = [value(button, "AXTitle") for button in children(header)]
        expected = VOLUME_COLUMNS[parameter]
        require(titles == ["L", "M", *expected], "Not an event-level list")
        rows = children(table, "AXRows")
        require(len(rows) == 4, "Expected four fixture rows")
        handles = [arrange, event, rail, *headers, selector, mode, path, table, *rows]
        return handles, (names, path_text, parameter, titles), rows

    def point(row, parameter):
        require(role(row) == "AXRow", "Invalid event row")
        cells = children(row)
        require(len(cells) == 8 and all(role(cell) == "AXCell" for cell in cells), "Malformed row")
        pos, kind, channel, number, level, info = [only(children(c), "cell field") for c in cells[2:]]
        require(role(pos) == "AXGroup" and value(kind, "AXDescription") in ("페이더", "Fader")
                and value(info, "AXDescription") == parameter, "Unexpected event type")
        ch, num, raw = [slider(role(c), value(c, "AXValue"), value(c, "AXValueDescription"))
                        for c in (channel, number, level)]
        event = {"position": position(value(pos, "AXDescription")), "channel": ch, "number": num,
                 "raw": raw, "value_settable": settable(level)}
        lock, event["lock"] = flag(cells[0])
        mute, event["mute"] = flag(cells[1])
        # A field can survive under a replacement cell. Bind the six data
        # cells as well as their children, as flag() already does for L and M.
        fields = (*cells[2:], kind, channel, number, info)
        return pos, level, lock + mute, fields, event

    def read():
        handles, binding, rows = context()
        _, _, parameter, titles = binding
        data = []
        controls = []
        seen = []
        for index, row in enumerate(rows):
            require(not any(ax.same(row, prior) for prior in rows[:index]), "Invalid event row")
            pos, level, flags, fields, event = point(row, parameter)
            # All four fixture rows display the same type, channel, number
            # and parameter. Equal values cannot establish separate owners.
            for label, group in (("position control", (pos,)), ("level control", (level,)),
                                   ("event flag", flags), ("event field", fields)):
                for handle in group:
                    require(not any(ax.same(handle, prior) for prior in seen), f"Shared {label}")
                    seen.append(handle)
            controls.append((pos, level, flags, fields))
            data.append(event)
        return handles, binding, rows, controls, {
            "selected_header": 4, "path_matches_header": True, "headers": titles, "events": data
        }

    def same_handles(left, right):
        return len(left) == len(right) and all(ax.same(a, b) for a, b in zip(left, right))

    before, binding, _, controls, first = read()
    after, repeated, rows, other_controls, second = read()
    require(same_handles(before, after) and binding == repeated and first == second
            and all(same_handles(a[:2], b[:2]) and same_handles(a[2], b[2]) and same_handles(a[3], b[3])
                    for a, b in zip(controls, other_controls)), "Changing automation list")
    # Recheck each field and its data after sampling the last event.
    _, _, parameter, _ = repeated
    for row, (pos, level, flags, fields), event in zip(rows, other_controls, second["events"]):
        current_pos, current_level, current_flags, current_fields, current_event = point(row, parameter)
        require(ax.same(current_level, level), "Changing automation level")
        require(same_handles(current_flags, flags), "Changing automation flags")
        require(same_handles(current_fields, fields), "Changing automation fields")
        require(ax.same(current_pos, pos) and current_event == event, "Changing automation point")
    # The second pass samples its owner before reading the rows. A switch
    # during those reads can otherwise leave two identical but stale snapshots.
    final, current, _ = context()
    require(same_handles(after, final) and repeated == current, "Changing automation target")
    expected = [[0, 4, 4, 240], [1, 1, 1, 1], [1, 4, 4, 240], [2, 1, 1, 1]]
    require([row["position"] for row in first["events"]] == expected
            and all((row["channel"], row["number"], row["raw"]) == (1, 7, 90) for row in first["events"]),
            "Expected the four original Volume events")
    result = {"first": first, "second": second}
    if allow_unknown_flags:
        result["partial"] = any((row[field] or {}).get("unknown", False)
                                for row in first["events"] for field in ("lock", "mute"))
    return result


if __name__ == "__main__":
    from AppKit import NSRunningApplication

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=pathlib.Path)
    parser.add_argument("--allow-unknown-flags", action="store_true")
    args = parser.parse_args()
    project = args.project.resolve(strict=True)
    require(project.is_dir() and project.suffix == ".logicx", "Expected a saved project copy")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"), "Logic")
    client = cb.AX(app.processIdentifier())
    try:
        print(json.dumps(observe(client, project, allow_unknown_flags=args.allow_unknown_flags), ensure_ascii=False))
    finally:
        client.close()
