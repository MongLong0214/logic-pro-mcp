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
    require(read["status"] in (cb.AX_SUCCESS, *cb.AX_ANSWERS), f"Unreadable {key} ({read['status']})")
    return read["value"]


def array(read, key):
    require(read["status"] == 0 and read["elements"] is not None, f"Unreadable {key} ({read['status']})")
    return read["elements"]


def rows_of(read):
    return array(read, "AXRows")


def undo_title(entries, expected=None):
    title, enabled = only(((title, enabled) for key, mods, title, enabled in entries
                           if isinstance(key, str) and key.upper() == "Z" and mods == 0), "Cmd-Z")
    require(isinstance(title, str) and title.strip() and isinstance(enabled, bool), "Unreadable Undo")
    if expected is not None:
        require(enabled and title == expected, "Unexpected Undo operation")
    return title


def validate_events(lang, headers, rows):
    names = {"ko": ["위치", "상태", "채널", "번호", "값", "길이/정보"],
             "en": ["Position", "Status", "Ch", "Num", "Val", "Length/Info"]}
    require(headers == ["L", "M", *names[lang]], "Expected event-level columns")
    require(rows and all(len(row) == 6 and all(isinstance(v, str) and v.strip() for v in row)
                         for row in rows), "Unreadable event cells")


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
    ax = cb.AX(app.processIdentifier())
    pid = app.processIdentifier()

    def check_pid():
        instances = NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10")
        check_process([instance.processIdentifier() for instance in instances], pid, os.getenv("LOGIC_PRO_BUNDLE_ID"))

    def value(item, key):
        return answer(ax.value(item, key), key)

    def children(item, key="AXChildren"):
        return array(ax.elements(item, key), key)

    def walk(item, depth=0):
        if depth > 25:
            raise RuntimeError("Tree exceeds observation depth")
        kind = role(item)
        require(kind not in ("AXSheet", "AXDialog"), "Unexpected sheet or dialog")
        yield item
        # Table rows are acquired through AXRows in events(). Empty flag cells
        # have no content tree and are outside the Arrange observation.
        if kind in ("AXTable", "AXRow", "AXCell"):
            return
        read = ax.elements(item, "AXChildren")
        if read["status"] == -25212 and kind == "AXLayoutArea":
            require(not children(item, "AXSelectedChildren"), "Empty lane with selected items")
            return
        if read["status"] in (-25205, -25212) and kind in {
            "AXButton", "AXStaticText", "AXTextField", "AXCheckBox", "AXSlider", "AXImage",
            "AXRadioButton", "AXMenuButton", "AXPopUpButton", "AXValueIndicator", "AXIncrementor",
            "AXLayoutItem", "AXSplitter", "AXHandle", "AXColumn", "AXSortButton"
        }:
            return
        for child in array(read, f"{kind} AXChildren"):
            yield from walk(child, depth + 1)

    def role(item):
        kind = value(item, "AXRole")
        require(kind, "Missing AXRole")
        return kind

    def owned(window):
        return owns_project(value(window, "AXDocument"), path)

    def project_windows():
        # Logic includes the floating help tag in AXWindows while the pointer rests on a control.
        return [w for w in children(ax.app, "AXWindows") if role(w) != "AXHelpTag"]

    def guard():
        check_pid()
        windows = project_windows()
        require(len(windows) == 1 and ax.same(windows[0], win) and owned(win)
                and value(win, "AXMain") and value(ax.app, "AXFrontmost"), "Wrong project or focus")
        # A missing AXSheets attribute does not exclude sheets in Logic.
        for _ in walk(win):
            pass
        check_pid()
        require(owned(win) and value(win, "AXMain") and value(ax.app, "AXFrontmost")
                and ax.same(only(project_windows(), "front window"), win), "Project changed during the walk")

    def menu(*trail):
        current = ax.copy(ax.app, "AXMenuBar")[1]
        for title in trail:
            if role(current) != "AXMenuBar":
                current = only((m for m in children(current) if role(m) == "AXMenu"), "menu")
            current = only((m for m in children(current) if value(m, "AXTitle") == title), title)
        return current

    def press(*trail):
        guard()
        if len(trail) > 1 and trail[0] == mix and trail[-1] != labels["Show Automation"]:
            read_lane()
        item = menu(*trail)
        check_pid()
        require(owned(win) and value(win, "AXMain") and value(ax.app, "AXFrontmost"), "Project changed")
        require(value(item, "AXEnabled") and ax.perform(item, "AXPress") == 0, "Menu action unavailable")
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
            expected = labels["Undo %@"].replace("%@", labels[operation]) if operation else None
            return undo_title(entries, expected)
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
        expected = pattern * 4 + ["AXLayoutArea"]
        # Conversion can remove the fourth automation button. The same
        # region and owner must still be present after the change.
        require(roles == expected or (converted and roles == pattern * 3 + ["AXLayoutArea"] * 2),
                "Unexpected lanes")
        areas = [c for c, kind in zip(nodes, roles) if kind == "AXLayoutArea"]

        def items(lane):
            read = ax.elements(lane, "AXChildren")
            if read["status"] == -25212 and not children(lane, "AXSelectedChildren"):
                return []
            return array(read, "lane children")

        region = only((item for lane in areas for item in items(lane)), "fixture region")
        selection = only((item for lane in areas for item in children(lane, "AXSelectedChildren")),
                         "selected region")
        require(ax.same(selection, region) and value(region, "AXSelected") is True
                and "MIDI" in (value(region, "AXHelp") or ""), "Selection disagrees")
        lane = ax.copy(region, "AXParent")[1]
        require(lane and ax.same(lane, areas[3]) and ax.same(only(children(lane, "AXSelectedChildren"),
                "owner selection"), region), "Expected the only region on track four")
        return region, lane

    def find_header(title):
        require(title, "Missing track description")
        return only((item for item in walk(win) if role(item) == "AXLayoutItem"
                     and value(item, "AXDescription") == title), "track header")

    def lane_controls(converted):
        current, lane = selected(converted=converted)
        require(ax.same(region, current) and ax.same(owner, lane), "Region changed")
        header = find_header(owner_title)
        return [only((c for c in children(header) if value(c, "AXDescription") == labels[name]), name)
                for name in ("Automation Parameter", "Automation Mode", "Automation Value")]

    def read_lane(converted=False):
        parameter, mode, button = lane_controls(converted)
        attr = cb.cfstring("AXValue")
        flag = ctypes.c_ubyte()
        check = ax.ax.AXUIElementIsAttributeSettable
        check.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        try:
            status = check(button, attr, ctypes.byref(flag))
        finally:
            ax.cf.CFRelease(attr)
        mode_value = value(mode, "AXValue")
        require(status == 0 and value(parameter, "AXValue") == labels["Volume"]
                and matches(mode_value, "automationModeRead") and value(button, "AXValueDescription"),
                "Expected a readable Volume lane in Read mode")
        return {"parameter": labels["Volume"], "mode": mode_value, "raw": value(button, "AXValue"),
                "display": value(button, "AXValueDescription"), "settable": bool(flag.value)}

    def readings(item, keys):
        attributes = {key: ax.value(item, key) for key in keys}
        for key, read in attributes.items():
            answer(read, key)
        return attributes

    def snapshot():
        current, lane = selected()
        require(ax.same(current, region) and ax.same(lane, owner), "Region changed during observation")
        bound = find_header(owner_title)
        require(ax.same(bound, header), "Track header changed")
        values = []

        def capture(item, path):
            require(len(path) <= 26, "Unexpected census depth")
            row = readings(item, ("AXRole", "AXDescription", "AXValue", "AXValueDescription", "AXSelected", "AXHelp"))
            kind = row["AXRole"]["value"]
            require(kind and kind not in ("AXSheet", "AXDialog"), "Missing role or open dialog")
            child_read = ax.elements(item, "AXChildren")
            if child_read["status"] in cb.AX_ANSWERS and kind in {
                "AXButton", "AXStaticText", "AXTextField", "AXSlider", "AXHandle", "AXCheckBox",
                "AXImage", "AXPopUpButton", "AXMenuButton", "AXValueIndicator", "AXRadioButton", "AXSplitter"
            }:
                nodes = []
            else:
                nodes = array(child_read, "header AXChildren" if path == [0] else f"{kind} AXChildren")
            row.update(path=path, child_status=child_read["status"], child_count=len(nodes))
            values.append(row)
            for index, child in enumerate(nodes):
                capture(child, path + [index])

        capture(bound, [0])
        capture(current, [1])
        controls = [row for row in values if len(row["path"]) == 2 and row["path"][0] == 0]
        parameter, mode, button = [only((row for row in controls if row["AXDescription"]["value"] == labels[name]), name)
                                   for name in ("Automation Parameter", "Automation Mode", "Automation Value")]
        require(parameter["AXValue"]["value"] == labels["Volume"]
                and matches(mode["AXValue"]["value"], "automationModeRead")
                and button["AXValueDescription"]["value"] and button["AXValue"]["status"] == cb.AX_SUCCESS,
                "Incomplete automation snapshot")
        encoded = json.dumps(values, sort_keys=True, ensure_ascii=False).encode()
        return {"nodes": len(values), "sha256": hashlib.sha256(encoded).hexdigest(), "readings": values}

    def flag(cell):
        read = ax.elements(cell, "AXChildren")
        if read["status"] != cb.AX_SUCCESS or read["elements"] is None:
            # Keep both independent diagnostics without certifying a missing child as an unset flag.
            return {"status": read["status"], "unreadable": True}
        nodes = read["elements"]
        if not nodes:
            return None
        item = only(nodes, "flag")
        state = readings(item, ("AXRole", "AXDescription", "AXValue", "AXValueDescription", "AXTitle", "AXSelected"))
        require(state["AXRole"]["value"], "Missing flag role")
        return state

    try:
        win = only(project_windows(), "initial window")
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
        require(ax.same(original, region) and value(region, "AXDescription") == original_name,
                "Selected region changed while showing automation")
        out["same_region_element"] = True
        out["lane"] = read_lane()
        out["undo_before"] = undo()
        if scenario != "baseline":
            before = snapshot()
            press(mix, labels["Create Track Automation"], labels["Create 2 Automation Points at Region Borders"])
            guard()
            out["undo_create"] = undo("Create 2 Track Automation Points at Region Borders")
            out["after_create"] = read_lane()
            after = snapshot()
            out["census"] = {"before": before, "after": after, "identical": before == after}
            require(out["undo_create"] and out["undo_create"] != out["undo_before"], "No new undo entry")
        if scenario == "convert":
            press(mix, labels["Convert Automation"], labels["Convert Visible Track Automation to Region Automation"])
            guard()
            out["undo_convert"] = undo("Convert Track Automation#und")
            out["after_conversion"] = read_lane(converted=True)
            require(out["undo_convert"] and out["undo_convert"] != out["undo_create"], "No conversion entry")
        press(labels["Window"], labels["Open Event List"])
        event_window = only((w for w in project_windows() if not ax.same(w, win)), "new window")
        out["event_document_matches"] = owned(event_window)
        require(out["event_document_matches"], "Event List owner unproven")

        def events():
            check_pid()
            require(owned(win) and owned(event_window) and len(project_windows()) == 2
                    and ax.same(only((w for w in project_windows() if not ax.same(w, win)), "Event List"), event_window),
                    "Event List window changed")
            table = only((t for t in walk(event_window) if role(t) == "AXTable"), "Event List table")
            header = ax.copy(table, "AXHeader")[1]
            require(header, "Missing event header")
            titles = []
            for button in children(header):
                require(role(button) == "AXButton" and value(button, "AXSubrole") == "AXSortButton",
                        "Unexpected header element")
                titles.append(value(button, "AXTitle"))
            result, flags = [], []
            for row in rows_of(ax.elements(table, "AXRows")):
                cells = children(row)
                require(len(cells) == 8 and all(role(cell) == "AXCell" for cell in cells),
                        "Incomplete event row")
                flags.append([flag(cell) for cell in cells[:2]])
                fields = [only(children(cell), "event field") for cell in cells[2:]]
                result.append([value(el, "AXDescription") or value(el, "AXValueDescription") for el in fields])
            validate_events(lang, titles, result)
            return {"headers": titles, "rows": result, "flags": flags}

        out["first"] = events()
        out["second"] = events()
        for sample in (out["first"], out["second"]):
            for pair in sample["flags"]:
                for state in pair:
                    if state and state.get("unreadable"):
                        raise RuntimeError(f"Unreadable flag AXChildren ({state['status']})")
        require(out["first"] == out["second"] and owned(event_window), "Changing event rows")
        out["stable"] = True
    finally:
        ax.close()


if __name__ == "__main__":
    language, fixture, scenario, output = sys.argv[1:]
    result = {"locale": language, "scenario": scenario}
    try:
        probe(language, fixture, scenario, result)
    except Exception as error:
        result["error"] = str(error) if isinstance(error, RuntimeError) else type(error).__name
        raise
    finally:
        pathlib.Path(output).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
