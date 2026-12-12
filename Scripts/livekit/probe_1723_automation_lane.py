#!/usr/bin/env python3
"""Measure a selected region's automation lane on a disposable R11 copy.

    python3 Scripts/livekit/probe_1723_automation_lane.py <binary> <ko|en> <copy.logicx> <baseline|create|convert> <out.json>

Run with only that copy open in Logic, automation hidden, one MIDI region selected.
Each run inserts Gain and opens an Event List. The create and convert runs create
track automation at region borders. Only convert moves visible automation into the
region. Use a fresh copy for each run and discard it unsaved.
"""
import ctypes
import json
import pathlib
import plistlib
import subprocess
import sys
import time
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge as cb, mcp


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
    return (url.scheme == "file" and url.netloc in ("", "localhost") and not url.query
            and not url.fragment and urllib.parse.unquote(url.path).rstrip("/") == str(project))


def rows_of(read):
    require(read["status"] == 0 and read["elements"] is not None, "Event List rows unreadable")
    return read["elements"]


def probe(binary, lang, project, scenario, out):
    from AppKit import NSRunningApplication

    require(scenario in {"baseline", "create", "convert"}, "Unknown measurement")
    require(lang in {"ko", "en"}, "Unsupported language")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"), "Logic")
    strings = (pathlib.Path(app.bundleURL().path()) / "Contents/Frameworks/Logic.framework/"
               "Versions/A/Resources" / f"{lang}.lproj/Localizable.strings")
    labels = plistlib.loads(subprocess.check_output(["plutil", "-convert", "xml1", "-o", "-", strings]))
    config = labels["Stereo"]
    mix = labels["Mix#mti"]
    path = pathlib.Path(project).resolve(strict=True)
    require(path.suffix == ".logicx" and path.is_dir(), "Expected a disposable Logic project")
    ax = cb.AX(app.processIdentifier())
    server = mcp.Server(binary)

    def value(item, key):
        return ax.value(item, key)["value"]

    def children(item, key="AXChildren"):
        return ax.elements(item, key)["elements"] or []

    def walk(item, depth=0):
        if depth > 25:
            raise RuntimeError("Tree exceeds observation depth")
        yield item
        for child in children(item):
            yield from walk(child, depth + 1)

    def role(item):
        return value(item, "AXRole")

    def owned(window):
        return owns_project(value(window, "AXDocument"), path)

    def project_windows():
        # Logic includes the floating help tag in AXWindows while the pointer rests on a control.
        return [w for w in children(ax.app, "AXWindows") if role(w) != "AXHelpTag"]

    def guard():
        windows = project_windows()
        require(len(windows) == 1 and ax.same(windows[0], win)
                and owned(win) and value(win, "AXMain") and not children(win, "AXSheets"),
                "Expected only the disposable Arrange window")
        subprocess.run(["osascript", "-e", '''on run argv
            tell application id "com.apple.logic10"
                if (count of documents) is not 1 then error "Wrong document count"
                set p to path of front document
                set wanted to item 1 of argv
                considering case
                    if p is not wanted and p is not (wanted & "/") then error "Wrong document"
                end considering
            end tell
        end run''', str(path)], check=True, timeout=8)
        if not value(ax.app, "AXFrontmost"):
            subprocess.run(["osascript", "-e", 'tell application id "com.apple.logic10" to activate'],
                           check=True, timeout=8)
            time.sleep(0.6)
        require(value(ax.app, "AXFrontmost") and owned(win) and value(win, "AXMain")
                and len(project_windows()) == 1 and not children(win, "AXSheets"),
                "Disposable Arrange window lost focus")

    def menu(*trail):
        current = ax.copy(ax.app, "AXMenuBar")[1]
        for title in trail:
            if role(current) != "AXMenuBar":
                current = only((m for m in children(current) if role(m) == "AXMenu"), "menu")
            current = only((m for m in children(current) if value(m, "AXTitle") == title), title)
        return current

    def press(*trail):
        guard()
        item = menu(*trail)
        require(value(item, "AXEnabled") and ax.perform(item, "AXPress") == 0, "Menu action unavailable")
        time.sleep(1)

    def undo():
        guard()
        root = menu(labels["Edit"])
        require(ax.perform(root, "AXPress") == 0, "Edit menu unavailable")
        time.sleep(0.4)
        edit = only(children(root), "Edit menu")
        try:
            return value(children(edit)[0], "AXTitle")
        finally:
            require(ax.perform(edit, "AXCancel") == 0, "Edit menu could not close")
            time.sleep(0.4)

    def selected():
        region = only((item for item in walk(win) if role(item) == "AXLayoutItem"
                       and value(item, "AXSelected") and role(ax.copy(item, "AXParent")[1]) == "AXLayoutArea"),
                      "selected region")
        lane = ax.copy(region, "AXParent")[1]
        require(ax.same(only(children(lane, "AXSelectedChildren"), "selected lane item"), region),
                "Selection disagrees")
        return region, lane

    def find_header(title):
        require(title, "Missing track description")
        return only((item for item in walk(win) if role(item) == "AXLayoutItem"
                     and value(item, "AXDescription") == title), "track header")

    def lane_controls():
        current, lane = selected()
        require(ax.same(region, current) and ax.same(owner, lane), "Region changed")
        header = find_header(owner_title)
        return [only((c for c in children(header) if value(c, "AXDescription") == labels[name]), name)
                for name in ("Automation Parameter", "Automation Mode", "Automation Value")]

    def read_lane():
        parameter, mode, button = lane_controls()
        attr = cb.cfstring("AXValue")
        flag = ctypes.c_ubyte()
        check = ax.ax.AXUIElementIsAttributeSettable
        check.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p]
        try:
            status = check(button, attr, ctypes.byref(flag))
        finally:
            ax.cf.CFRelease(attr)
        return {"parameter": value(parameter, "AXValue"), "mode": value(mode, "AXValue"),
                "raw": value(button, "AXValue"), "display": value(button, "AXValueDescription"),
                "settable": bool(flag.value) if status == 0 else None}

    def snapshot():
        keys = ["AXRole", "AXDescription", "AXValue", "AXValueDescription", "AXSelected", "AXHelp"]
        return [[value(el, key) for key in keys] for el in walk(win)]


    try:
        win = only(project_windows(), "initial window")
        guard()
        menu(mix, labels["Show Automation"])
        original, area = selected()
        owner_title = value(area, "AXDescription")
        original_name = value(original, "AXDescription")
        header = find_header(owner_title)
        rail = ax.copy(header, "AXParent")[1]
        headers = [h for h in children(rail) if role(h) == "AXLayoutItem"]
        index = only((i for i, h in enumerate(headers) if ax.same(h, header)), "track index")
        out["before"] = {"track": owner_title, "region": original_name, "index": index}
        server.start()
        guard()
        reply = server.tool("logic_mixer", "insert_plugin", {
            "track": index, "plugin_name": "Gain", "configuration": config, "confirmed": True
        })["body"] or {}
        out["insert"] = {k: reply.get(k) for k in ("verified", "observed_plugin_name", "track", "error")}
        require(reply.get("verified") and reply.get("observed_plugin_name") == "Gain", "Gain unverified")
        check_region, check_area = selected()
        require(value(check_region, "AXDescription") == original_name
                and value(check_area, "AXDescription") == owner_title, "Selection changed after insert")
        press(mix, labels["Show Automation"])
        region, owner = selected()
        require(value(region, "AXDescription") == original_name, "Selected region name changed")
        out["same_region_element"] = ax.same(check_region, region)
        require(out["same_region_element"], "Lost selected region during view change")
        out["selection"] = {"track": value(owner, "AXDescription"), "region": value(region, "AXDescription")}
        out["lane"] = read_lane()
        out["undo_before"] = undo()
        if scenario != "baseline":
            before = snapshot()
            press(mix, labels["Create Track Automation"], labels["Create 2 Automation Points at Region Borders"])
            guard()
            out["undo_create"] = undo()
            out["after_create"] = read_lane()
            after = snapshot()
            out["census"] = {"before": len(before), "after": len(after), "identical": before == after}
            require(out["undo_create"] and out["undo_create"] != out["undo_before"], "No new undo entry")
        if scenario == "convert":
            press(mix, labels["Convert Automation"], labels["Convert Visible Track Automation to Region Automation"])
            guard()
            out["undo_convert"] = undo()
            out["after_conversion"] = read_lane()
            require(out["undo_convert"] and out["undo_convert"] != out["undo_create"], "No conversion entry")
        press(labels["Window"], labels["Open Event List"])
        event_window = only((w for w in project_windows() if not ax.same(w, win)), "new window")
        out["event_document_matches"] = owned(event_window)
        require(out["event_document_matches"], "Event List owner unproven")
        def events():
            require(owned(event_window), "Event List window changed")
            table = only((t for t in walk(event_window) if role(t) == "AXTable"), "Event List table")
            return [[[value(el, key) for key in ("AXDescription", "AXValueDescription")]
                     for cell in children(row) for el in children(cell)]
                    for row in rows_of(ax.elements(table, "AXRows"))]

        out["events"] = events()
        out["stable"] = events() == out["events"]
        require(out["stable"], "Changing event rows")
    finally:
        server.stop()
        ax.close()


if __name__ == "__main__":
    binary, language, fixture, scenario, output = sys.argv[1:]
    result = {"locale": language, "scenario": scenario}
    try:
        probe(binary, language, fixture, scenario, result)
    except Exception as error:
        result["error"] = str(error) if isinstance(error, RuntimeError) else type(error).__name
        raise
    finally:
        pathlib.Path(output).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n")
