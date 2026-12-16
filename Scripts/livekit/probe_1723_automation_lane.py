#!/usr/bin/env python3
"""Measure a selected region's automation lane on a disposable R11 copy.

    python3 Scripts/livekit/probe_1723_automation_lane.py <ko|en> <copy.logicx> <baseline|create|convert> <out.json>

Run with only that copy open in Logic, automation hidden, one MIDI region selected.
Each run opens an Event List. The create and convert runs create
track automation at region borders. Only convert moves visible automation into the
region. Use a fresh copy for each run and discard it unsaved.
"""
import ctypes
import hashlib
import json
import math
import os
import pathlib
import plistlib
import subprocess
import sys
import time
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge as cb
from logic_live_ax import matches

FILE_SCHEME = "file"
SCENARIOS = ("baseline", "create", "convert")
KNOWN = (cb.AX_SUCCESS, *cb.AX_ANSWERS)
# Roles this probe has read as childless. Only these may answer AXChildren with -25205 or -25212 and
# still count as read. A slider carries an AXValueIndicator and a layout item carries controls, so
# either one answering "no children" is an unread node.
LEAVES = frozenset({"AXButton", "AXStaticText", "AXTextField", "AXCheckBox", "AXImage", "AXRadioButton",
                    "AXMenuButton", "AXPopUpButton", "AXValueIndicator", "AXIncrementor", "AXSplitter",
                    "AXHandle", "AXColumn"})
CENSUS_KEYS = ("AXRole", "AXDescription", "AXValue", "AXValueDescription", "AXSelected", "AXHelp")
FLAG_KEYS = ("AXRole", "AXDescription", "AXValue", "AXValueDescription", "AXTitle", "AXSelected")
FIELD_KEYS = ("AXRole", "AXDescription", "AXValue", "AXValueDescription")
COLUMNS = ("Position", "Status", "Ch", "Num", "Val", "Length/Info")
# The one attribute each data column shows, as EventListReadbackCollector.rawCell reads it. Two reads
# agree only when every FIELD_KEYS reading agrees, so no attribute can hide a change in another.
SHOWN = {"Position": "AXDescription", "Status": "AXDescription", "Ch": "AXValue", "Num": "AXValue",
         "Val": "AXValueDescription", "Length/Info": "AXDescription"}


def only(items, name):
    values = list(items)
    if len(values) != 1:
        raise RuntimeError(f"Expected one {name}, found {len(values)}")
    return values[0]


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def owns_project(document, project):
    url = urllib.parse.urlsplit(document or "")
    return (url.scheme == FILE_SCHEME and url.netloc in ("", "localhost") and not url.query
            and not url.fragment and urllib.parse.unquote(url.path).rstrip("/") == str(project))


def check_process(pids, expected, override):
    require(pids == [expected] and override in (None, "", "com.apple.logic10"),
            "Conflicting Logic process selection")


def answer(read, key):
    require(read["status"] in KNOWN, f"Unreadable {key} ({read['status']})")
    return read["value"]


def array(read, key):
    require(read["status"] == 0 and read["elements"] is not None, f"Unreadable {key} ({read['status']})")
    return read["elements"]


def child_list(ax, item, kind):
    """(status, children, gap): the one rule for whether a node's children were read.

    Children are known when AXChildren succeeds, when a role in LEAVES answers -25205 or -25212, or
    when an arrangement lane answers -25212 and reads an empty selection (the measured empty lane).
    Anything else is a gap, so no traversal can pass an unread container as empty.
    """
    read = ax.elements(item, "AXChildren")
    status, nodes = read["status"], read["elements"]
    if status == cb.AX_SUCCESS and nodes is not None:
        return status, nodes, None
    if status in cb.AX_ANSWERS and kind in LEAVES:
        return status, [], None
    if status == cb.AX_NO_VALUE and kind == "AXLayoutArea":
        chosen = ax.elements(item, "AXSelectedChildren")
        if chosen["status"] == cb.AX_SUCCESS and chosen["elements"] == []:
            return status, [], None
    return status, [], f"{kind} AXChildren ({status})"


class Capture:
    """One sample. An unanswered read is recorded as a gap and the capture goes on, so a failed
    sample is kept whole. The caller refuses any sample with a gap."""

    def __init__(self, ax):
        self.ax, self.gaps = ax, []

    def expect(self, condition, reason):
        if not condition:
            self.gaps.append(reason)
        return bool(condition)

    def attrs(self, item, keys, where):
        reads = {key: self.ax.value(item, key) for key in keys}
        for key, read in reads.items():
            self.expect(read["status"] in KNOWN, f"{where} {key} ({read['status']})")
        return reads

    def children(self, item, kind, where):
        status, nodes, gap = child_list(self.ax, item, kind)
        self.expect(gap is None, f"{where} {gap}")
        return status, nodes

    def array(self, read, where):
        ok = self.expect(read["status"] == cb.AX_SUCCESS and read["elements"] is not None,
                         f"{where} ({read['status']})")
        return read["elements"] if ok else []


def complete(sample, name):
    require(not sample["gaps"], f"Incomplete {name}: {'; '.join(sample['gaps'][:3])}")


def readable_volume(level):
    raw, display = level["AXValue"], level["AXValueDescription"]
    number, text = raw["value"], display["value"]
    return (raw["status"] == display["status"] == cb.AX_SUCCESS
            and type(number) in (int, float) and math.isfinite(number)
            and isinstance(text, str) and bool(text.strip()))


def shown(column, reading):
    read = reading[SHOWN[column]] if reading else None
    return read["value"] if read and read["status"] == cb.AX_SUCCESS else None


def undo_title(entries, expected=None):
    title, enabled = only(((title, enabled) for key, mods, title, enabled in entries
                           if isinstance(key, str) and key.upper() == "Z" and mods == 0), "Cmd-Z")
    require(isinstance(title, str) and title.strip() and isinstance(enabled, bool), "Unreadable Undo")
    if expected is not None:
        require(enabled and title == expected, "Unexpected Undo operation")
    return title


def event_gaps(lang, headers, rows):
    names = {"ko": ["위치", "상태", "채널", "번호", "값", "길이/정보"],
             "en": ["Position", "Status", "Ch", "Num", "Val", "Length/Info"]}
    gaps = [] if headers == ["L", "M", *names[lang]] else ["Expected event-level columns"]
    if not rows:
        gaps.append("No event rows")
    for n, row in enumerate(rows):
        if len(row) != len(COLUMNS):
            gaps.append(f"row {n} has {len(row)} fields")
            continue
        for column, value in zip(COLUMNS, row):
            if not (isinstance(value, str) and value.strip()
                    or isinstance(value, (int, float)) and not isinstance(value, bool)):
                gaps.append(f"row {n} {column} shows nothing in {SHOWN[column]}")
    return gaps


def probe(lang, project, scenario, out):
    from AppKit import NSRunningApplication

    require(scenario in SCENARIOS, "Unknown measurement")
    require(lang in {"ko", "en"}, "Unsupported language")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"), "Logic")
    strings = (pathlib.Path(app.bundleURL().path()) / "Contents/Frameworks/Logic.framework/"
               "Versions/A/Resources" / f"{lang}.lproj/Localizable.strings")
    labels = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", strings]))
    mix = labels["Mix#mti"]
    path = pathlib.Path(project).resolve(strict=True)
    require(path.suffix == ".logicx" and path.is_dir(), "Expected a disposable Logic project")
    package = path.stat()
    ax = cb.AX(app.processIdentifier())
    pid = app.processIdentifier()
    expected = []  # the project's windows, in the order they opened

    def check_pid():
        instances = NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10")
        check_process([instance.processIdentifier() for instance in instances], pid, os.getenv("LOGIC_PRO_BUNDLE_ID"))

    def value(item, key):
        return answer(ax.value(item, key), key)

    def children(item, key="AXChildren"):
        return array(ax.elements(item, key), key)

    def kids(item, kind):
        _, nodes, gap = child_list(ax, item, kind)
        require(gap is None, f"Incomplete tree: {gap}")
        return nodes

    def walk(item, ancestors=()):
        require(len(ancestors) <= 25, "Tree exceeds observation depth")
        kind = role(item)
        require(kind not in ("AXSheet", "AXDialog"), "Unexpected sheet or dialog")
        yield item
        # Table rows are read through AXRows in events().
        if kind in ("AXTable", "AXRow", "AXCell"):
            return
        # These displayed controls outside the track header and contents
        # answered noValue on the fixture. Never extend this to the lane census.
        if ancestors + (kind,) in (
            ("AXWindow", "AXToolbar", "AXGroup", "AXGroup", "AXSlider"),
            ("AXWindow", "AXGroup", "AXGroup", "AXSplitGroup", "AXSplitGroup",
             "AXScrollArea", "AXLayoutArea", "AXLayoutItem"),
        ):
            status, nodes, gap = child_list(ax, item, kind)
            if status == cb.AX_NO_VALUE and value(item, "AXValueDescription"):
                return
            require(gap is None, f"Incomplete tree: {gap}")
        else:
            nodes = kids(item, kind)
        for child in nodes:
            yield from walk(child, ancestors + (kind,))

    def role(item):
        kind = value(item, "AXRole")
        require(kind, "Missing AXRole")
        return kind

    def owned(window):
        if not owns_project(value(window, "AXDocument"), path):
            return False
        try:
            return os.path.samestat(package, path.lstat())
        except OSError:
            return False

    def project_windows():
        # Logic includes the floating help tag in AXWindows while the pointer rests on a control.
        return [w for w in children(ax.app, "AXWindows") if role(w) != "AXHelpTag"]

    def focused():
        check_pid()
        windows = project_windows()
        require(len(windows) == len(expected) and all(any(ax.same(w, e) for w in windows) for e in expected)
                and all(owned(w) for w in expected) and any(value(w, "AXMain") is True for w in expected)
                and value(ax.app, "AXFrontmost") is True, "Wrong project or focus")

    def guard():
        """Every precondition, checked before every action and every capture."""
        focused()
        for window in expected:
            # Logic answers AXSheets as unsupported even with a sheet open, so that answer defers to
            # the descendant walk. A listed sheet or an unreadable list refuses.
            sheets = ax.elements(window, "AXSheets")
            require(sheets["status"] in cb.AX_ANSWERS
                    or (sheets["status"] == cb.AX_SUCCESS and sheets["elements"] == []),
                    f"Sheet or unreadable AXSheets ({sheets['status']})")
            for _ in walk(window):
                pass
        focused()

    def menu(*trail):
        current = ax.copy(ax.app, "AXMenuBar")[1]
        for title in trail:
            if role(current) != "AXMenuBar":
                current = only((m for m in children(current) if role(m) == "AXMenu"), "menu")
            current = only((m for m in children(current) if value(m, "AXTitle") == title), title)
        return current

    def confirm_lane(converted=False):
        # A selected region can remain on track four while another header becomes active.
        complete(read_lane(converted=converted), "lane")
        current = children(rail)
        require(len(current) == len(headers) and all(ax.same(a, b) for a, b in zip(current, headers))
                and ax.same(ax.copy(header, "AXParent")[1], rail)
                and ax.same(only(children(rail, "AXSelectedChildren"), "selected track"), header),
                "Automation track changed")

    def press(*trail):
        guard()
        item = menu(*trail)
        require(value(item, "AXEnabled") is True, "Menu action unavailable")
        # Enablement is another host read. Renew the target after that read
        # and before dispatching either of the data-changing commands.
        if len(trail) > 1 and trail[0] == mix and trail[-1] != labels["Show Automation"]:
            confirm_lane()
            require(ax.same(menu(*trail), item), "Automation command changed")
            require(value(item, "AXEnabled") is True, "Menu action unavailable")
            # Menu re-resolution and its final enabled read can change the lane.
            confirm_lane()
        focused()
        require(ax.perform(item, "AXPress") == 0, "Menu action unavailable")
        time.sleep(1)

    def undo(operation=None):
        guard()
        root = menu(labels["Edit"])
        require(ax.perform(root, "AXPress") == 0, "Edit menu unavailable")
        time.sleep(0.4)
        edit = only(children(root), "Edit menu")
        try:
            entries = [(value(item, "AXMenuItemCmdChar"), value(item, "AXMenuItemCmdModifiers"),
                        value(item, "AXTitle"), value(item, "AXEnabled")) for item in children(edit)]
            expected_title = labels["Undo %@"].replace("%@", labels[operation]) if operation else None
            return undo_title(entries, expected_title)
        finally:
            require(ax.perform(edit, "AXCancel") == 0, "Edit menu could not close")
            time.sleep(0.4)

    def selected(visible=True, converted=False):
        group = only((e for e in walk(win) if role(e) == "AXGroup"
                      and matches(value(e, "AXDescription"), "trackContentExplicit")), "track contents")
        nodes = children(group)
        # Show Automation adds a button after each of the four tracks.
        # The trailing empty drop area has no automation button.
        pattern = ["AXLayoutArea", "AXButton"] if visible else ["AXLayoutArea"]
        roles = [role(c) for c in nodes]
        lanes = pattern * 4 + ["AXLayoutArea"]
        # Conversion can remove the fourth automation button. The same
        # region and owner must still be present after the change.
        require(roles == lanes or (converted and roles == pattern * 3 + ["AXLayoutArea"] * 2),
                "Unexpected lanes")
        areas = [c for c, kind in zip(nodes, roles) if kind == "AXLayoutArea"]
        # Keep the lane with each observation. A stale parent and selection
        # can agree with one another after the region has moved elsewhere.
        member_lane, region = only(((lane, item) for lane in areas for item in kids(lane, "AXLayoutArea")),
                                   "fixture region")
        selected_lane, selection = only(((lane, item) for lane in areas for item in children(lane, "AXSelectedChildren")),
                                        "selected region")
        require(ax.same(member_lane, areas[3]) and ax.same(selected_lane, member_lane)
                and ax.same(selection, region) and value(region, "AXSelected") is True
                and "MIDI" in (value(region, "AXHelp") or ""), "Selection disagrees")
        lane = ax.copy(region, "AXParent")[1]
        require(lane and ax.same(lane, member_lane)
                and ax.same(only(children(lane, "AXSelectedChildren"), "owner selection"), region)
                and ax.same(only(kids(lane, "AXLayoutArea"), "owner region"), region),
                "Expected the only region on track four")
        return region, lane

    def find_header(title):
        require(title, "Missing track description")
        return only((item for item in walk(win) if role(item) == "AXLayoutItem"
                     and value(item, "AXDescription") == title), "track header")

    def lane_controls(converted):
        current, lane = selected(converted=converted)
        require(ax.same(region, current) and ax.same(owner, lane), "Region changed")
        require(value(current, "AXDescription") == original_name
                and ax.value(lane, "AXDescription") == visible_description, "Region or track renamed")
        require(ax.same(find_header(owner_title), header), "Track header changed")
        controls = children(header)
        return [only((c for c in controls if value(c, "AXDescription") == labels[name]), name)
                for name in ("Automation Parameter", "Automation Mode", "Automation Value")]

    def read_lane(converted=False):
        guard()
        controls = lane_controls(converted)
        parameter, mode, button = controls
        attr = cb.cfstring("AXValue")
        flag = ctypes.c_ubyte()
        check = ax.ax.AXUIElementIsAttributeSettable
        check.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        try:
            status = check(button, attr, ctypes.byref(flag))
        finally:
            ax.cf.CFRelease(attr)
        c = Capture(ax)
        c.expect(status == 0, f"Automation Value settable ({status})")
        name = c.attrs(parameter, ("AXValue",), "Automation Parameter")["AXValue"]["value"]
        mode_value = c.attrs(mode, ("AXValue",), "Automation Mode")["AXValue"]["value"]
        level = c.attrs(button, ("AXValue", "AXValueDescription"), "Automation Value")
        c.expect(name == labels["Volume"] and isinstance(mode_value, str) and matches(mode_value, "automationModeRead")
                 and readable_volume(level), "Expected a readable Volume lane in Read mode")
        # A detached control can keep returning its previous value.
        renewed = lane_controls(converted)
        require(all(ax.same(a, b) for a, b in zip(controls, renewed)), "Automation controls changed")
        return {"parameter": name, "mode": mode_value, "raw": level["AXValue"]["value"],
                "display": level["AXValueDescription"]["value"], "settable": bool(flag.value), "gaps": c.gaps}

    def snapshot():
        guard()
        current, lane = selected()
        require(ax.same(current, region) and ax.same(lane, owner), "Region changed during observation")
        require(ax.same(find_header(owner_title), header), "Track header changed")
        c, values = Capture(ax), []

        def visit(item, path):
            if not c.expect(len(path) <= 26, f"census {path} exceeds the observation depth"):
                return
            row = c.attrs(item, CENSUS_KEYS, f"census {path}")
            kind = row["AXRole"]["value"]
            c.expect(row["AXRole"]["status"] == cb.AX_SUCCESS and kind and kind not in ("AXSheet", "AXDialog"),
                     f"census {path} role {kind!r}")
            status, nodes = c.children(item, kind, f"census {path}")
            row.update(path=path, child_status=status, child_count=len(nodes))
            values.append(row)
            for index, child in enumerate(nodes):
                visit(child, path + [index])

        visit(header, [0])
        visit(current, [1])
        controls = [row for row in values if len(row["path"]) == 2 and row["path"][0] == 0]
        found = [[row for row in controls if row["AXDescription"]["value"] == labels[name]]
                 for name in ("Automation Parameter", "Automation Mode", "Automation Value")]
        if c.expect(all(len(rows) == 1 for rows in found), "Automation controls are not unique in the census"):
            parameter, mode, button = (rows[0] for rows in found)
            mode_value = mode["AXValue"]["value"]
            c.expect(parameter["AXValue"]["value"] == labels["Volume"]
                     and isinstance(mode_value, str) and matches(mode_value, "automationModeRead")
                     and readable_volume(button), "Incomplete automation snapshot")
        encoded = json.dumps(values, sort_keys=True, ensure_ascii=False).encode()
        return {"nodes": len(values), "sha256": hashlib.sha256(encoded).hexdigest(), "readings": values,
                "gaps": c.gaps}

    def flag(c, cell, where):
        status, nodes, gap = child_list(ax, cell, "AXCell")
        if not c.expect(gap is None, f"{where} {gap}"):
            return {"status": status, "unreadable": True}
        if not nodes:
            return None  # an unset flag is an empty cell (EventListReadbackCollector.readRow)
        if not c.expect(len(nodes) == 1, f"{where} has {len(nodes)} children"):
            return {"children": len(nodes)}
        state = c.attrs(nodes[0], FLAG_KEYS, where)
        c.expect(state["AXRole"]["status"] == cb.AX_SUCCESS and state["AXRole"]["value"], f"{where} role")
        return state

    def events(table):
        guard()
        c = Capture(ax)
        status, heading = ax.copy(table, "AXHeader")
        titles = []
        if c.expect(status == cb.AX_SUCCESS and heading, f"Event header ({status})"):
            for button in c.children(heading, None, "Event header")[1]:
                attrs = c.attrs(button, ("AXRole", "AXSubrole", "AXTitle"), "Event header")
                c.expect(attrs["AXRole"]["value"] == "AXButton" and attrs["AXSubrole"]["value"] == "AXSortButton",
                         "Unexpected header element")
                titles.append(attrs["AXTitle"]["value"])
        rows, fields, flags = [], [], []
        for n, row in enumerate(c.array(ax.elements(table, "AXRows"), "AXRows")):
            cells = c.children(row, "AXRow", f"row {n}")[1]
            kinds = [c.attrs(cell, ("AXRole",), f"row {n}")["AXRole"]["value"] for cell in cells]
            if not c.expect(kinds == ["AXCell"] * 8, f"row {n} cells {kinds}"):
                continue
            flags.append([flag(c, cell, f"row {n} {name}") for cell, name in zip(cells, ("L", "M"))])
            readings = []
            for cell, column in zip(cells[2:], COLUMNS):
                nodes = c.children(cell, "AXCell", f"row {n} {column}")[1]
                one = c.expect(len(nodes) == 1, f"row {n} {column} has {len(nodes)} fields")
                readings.append(c.attrs(nodes[0], FIELD_KEYS, f"row {n} {column}") if one else None)
            fields.append(readings)
            rows.append([shown(column, reading) for column, reading in zip(COLUMNS, readings)])
        c.gaps += event_gaps(lang, titles, rows)
        return {"headers": titles, "rows": rows, "fields": fields, "flags": flags, "gaps": c.gaps}

    try:
        win = only(project_windows(), "initial window")
        expected.append(win)
        guard()
        menu(mix, labels["Show Automation"])
        for name in ("Undo %@", "Create 2 Track Automation Points at Region Borders",
                     "Convert Track Automation#und", "Volume"):
            require(labels.get(name), f"Missing label for {name}")
        original, area = selected(visible=False)
        owner_title = value(area, "AXDescription")
        original_name = value(original, "AXDescription")
        header = find_header(owner_title)
        rail = ax.copy(header, "AXParent")[1]
        headers = [h for h in children(rail) if role(h) == "AXLayoutItem"]
        index = only((i for i, h in enumerate(headers) if ax.same(h, header)), "track index")
        out["before"] = {"index": index}
        require(len(headers) == len(children(rail)) == 4 and index == 3 and original_name, "Expected the four-track fixture")
        press(mix, labels["Show Automation"])
        region, owner = selected()
        # Logic can reject AXDescription on the visible layout area.
        # In that case the original header supplies the track name.
        visible_description = ax.value(owner, "AXDescription")
        require(visible_description == {"status": -25201, "value": None}
                or (visible_description["status"] == cb.AX_SUCCESS
                    and visible_description["value"] == owner_title), "Unexpected visible lane")
        require(ax.same(original, region) and value(region, "AXDescription") == original_name,
                "Selected region changed while showing automation")
        out["same_region_element"] = True
        out["lane"] = read_lane()
        complete(out["lane"], "lane")
        out["undo_before"] = undo()
        if scenario != "baseline":
            out["census"] = {"before": snapshot()}
            complete(out["census"]["before"], "census before creation")
            press(mix, labels["Create Track Automation"], labels["Create 2 Automation Points at Region Borders"])
            out["undo_create"] = undo("Create 2 Track Automation Points at Region Borders")
            out["after_create"] = read_lane()
            complete(out["after_create"], "lane after creation")
            out["census"]["after"] = snapshot()
            complete(out["census"]["after"], "census after creation")
            out["census"]["identical"] = out["census"]["before"] == out["census"]["after"]
            require(out["undo_create"] and out["undo_create"] != out["undo_before"], "No new undo entry")
        if scenario == "convert":
            press(mix, labels["Convert Automation"], labels["Convert Visible Track Automation to Region Automation"])
            out["undo_convert"] = undo("Convert Track Automation#und")
            out["after_conversion"] = read_lane(converted=True)
            complete(out["after_conversion"], "lane after conversion")
            require(out["undo_convert"] and out["undo_convert"] != out["undo_create"], "No conversion entry")
        press(labels["Window"], labels["Open Event List"])
        event_window = only((w for w in project_windows() if not ax.same(w, win)), "new window")
        out["event_document_matches"] = owned(event_window)
        require(out["event_document_matches"], "Event List owner unproven")
        expected.append(event_window)
        table = only((t for t in walk(event_window) if role(t) == "AXTable"), "Event List table")
        out["first"] = events(table)
        out["second"] = events(table)
        complete(out["first"], "first Event List read")
        complete(out["second"], "second Event List read")
        require(out["first"] == out["second"] and owned(event_window), "Changing event rows")
        # A detached table can continue serving its old rows after a target change.
        confirm_lane(converted=scenario == "convert")
        current = only((t for t in walk(event_window) if role(t) == "AXTable"), "Event List table")
        require(ax.same(current, table), "Event List table changed")
        focused()
        out["stable"] = True
    finally:
        ax.close()


if __name__ == "__main__":
    language, fixture, scenario, output = sys.argv[1:]
    result = {"locale": language, "scenario": scenario}
    try:
        probe(language, fixture, scenario, result)
    except Exception as error:
        result["error"] = str(error) if isinstance(error, RuntimeError) else type(error).__name__
        raise
    finally:
        pathlib.Path(output).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
