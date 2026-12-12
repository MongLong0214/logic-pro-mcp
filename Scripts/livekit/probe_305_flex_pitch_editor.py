#!/usr/bin/env python3
"""Inspect a selected Korean audio region in a separate Audio Track Editor.

Use the saved disposable four-track project after preparing Flex Pitch.
This reads AXChildren, retains failure statuses and checks the region twice.
A visible mode and matching hierarchy alone cannot certify analysis or notes.
"""
import collections
import ctypes
import json
import pathlib
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge as cb


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def only(items, label):
    items = list(items)
    require(len(items) == 1, f"Expected one {label}, found {len(items)}")
    return items[0]


def project_url(text, path):
    parsed = urllib.parse.urlsplit(text or "")
    return (parsed.scheme == "file" and parsed.netloc in ("", "localhost") and not parsed.query
            and not parsed.fragment and urllib.parse.unquote(parsed.path).rstrip("/") == str(path))


def children_result(result):
    if result["status"] == 0:
        require(result["elements"] is not None, "Malformed child array")
        return result["elements"]
    require(result["status"] in cb.AX_ANSWERS, "Unresolved AXChildren error")
    return None


def observe(ax, project, region_name):
    def value(item, key):
        r = ax.value(item, key)
        require(r["status"] in (cb.AX_SUCCESS, *cb.AX_ANSWERS), f"Unreadable {key}")
        return r["value"]

    def role(item):
        kind = value(item, "AXRole")
        require(kind and kind not in ("AXSheet", "AXDialog"), "Dialog or missing role")
        return kind

    def attribute_names(element):
        read = ax.ax.AXUIElementCopyAttributeNames
        read.argtypes = (ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p))
        ref = ctypes.c_void_p()
        require(read(element, ctypes.byref(ref)) == 0 and ref.value, "Missing attribute names")
        try:
            return sorted(cb.to_python(ref.value))
        finally:
            ax.cf.CFRelease(ref)

    def census(root, arrange=False):
        entries = []

        def visit(item, depth):
            require(depth <= 24 and len(entries) < 1500, "Observation budget exceeded")
            kind = role(item)
            if arrange and kind not in ("AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup",
                                        "AXList", "AXLayoutArea", "AXLayoutItem"):
                return
            result = ax.elements(item, "AXChildren")
            try:
                children = children_result(result)
            except RuntimeError as error:
                raise RuntimeError(f"Unreadable {kind} children at depth {depth}, "
                                   f"status {result['status']}, arrange={arrange}") from error
            entries.append((item, kind, result["status"], children))
            if children is not None:
                for child in children:
                    visit(child, depth + 1)

        visit(root, 0)
        return entries

    def check_windows():
        result = ax.elements(ax.app, "AXWindows")
        require(result["status"] == 0 and result["elements"] is not None, "Unreadable windows")
        windows = [w for w in result["elements"] if role(w) != "AXHelpTag"]
        require(len(windows) == 2 and all(role(w) == "AXWindow" and project_url(value(w, "AXDocument"), project)
                                          for w in windows), "Expected two windows on the same saved copy")
        editor = only((w for w in windows if value(w, "AXMain")), "main editor")
        arrange = only((w for w in windows if not ax.same(editor, w)), "Arrange window")
        return arrange, editor

    def capture():
        arrange, editor = check_windows()
        tracks = census(arrange, arrange=True)
        tree = census(editor)
        rail = only((e for e, kind, _, _ in tracks if kind == "AXGroup"
                     and value(e, "AXDescription") == "트랙 헤더"), "Arrange rail")
        headers = children_result(ax.elements(rail, "AXChildren"))
        require(headers and len(headers) == 4 and all(role(h) == "AXLayoutItem" for h in headers),
                "Unexpected fixture")
        selected = children_result(ax.elements(rail, "AXSelectedChildren"))
        require(selected and len(selected) == 1 and ax.same(selected[0], headers[0]), "Wrong selected track")
        label = value(headers[0], "AXDescription")
        require(label and sum(value(h, "AXDescription") == label for h in headers) == 1, "Ambiguous track")

        def region(entries):
            item = only((e for e, kind, _, _ in entries if kind == "AXLayoutItem"
                         and value(e, "AXDescription") == region_name), "audio region")
            lane = ax.copy(item, "AXParent")[1]
            require(lane and role(lane) == "AXLayoutArea" and value(lane, "AXDescription") == label
                    and "오디오 리전" in (value(item, "AXHelp") or ""), "Wrong region type or parent")
            return item

        source = region(tracks)
        require(value(source, "AXSelected") is True, "Unselected source")
        item = region(tree)
        mode = only((e for e, kind, _, _ in tree if kind == "AXPopUpButton"
                     and value(e, "AXValue") == "Flex Pitch"), "Flex Pitch mode")
        show = only((e for e, kind, _, _ in tree if kind == "AXCheckBox"
                     and (value(e, "AXHelp") or "").startswith("Flex 보기/가리기")), "Flex view")
        require(value(show, "AXValue") == 1 and value(mode, "AXEnabled"), "Inactive Flex controls")
        direct = children_result(ax.elements(item, "AXChildren"))
        require(direct is not None, "Unreadable editor region children")
        statuses = collections.Counter(str(s) for _, _, s, _ in tree)
        names = collections.Counter(tuple(attribute_names(e)) for e, _, _, _ in tree)
        current = check_windows()
        require(ax.same(arrange, current[0]) and ax.same(editor, current[1]), "Context changed")
        return [arrange, editor, selected[0], source, item, mode, show], {
            "track_one_based": 1, "source_selected": True, "matching_audio_region": True,
            "flex_view": value(show, "AXValue"), "mode": value(mode, "AXValue"),
            "editor_roles": collections.Counter(kind for _, kind, _, _ in tree),
            "editor_child_status_counts": statuses, "region_child_roles": [role(c) for c in direct],
            "region_attributes": attribute_names(item),
            "editor_attribute_sets": [{"attributes": list(keys), "count": n} for keys, n in sorted(names.items())],
            "traversal_limit_hit": False, "analysis_completion_from_editor": None, "notes": None,
        }

    first, a = capture()
    second, b = capture()
    require(all(ax.same(x, y) for x, y in zip(first, second)) and a == b, "Changing editor observation")
    return {"stable_observations": 2, "editor": a}


if __name__ == "__main__":
    from AppKit import NSRunningApplication

    project = pathlib.Path(sys.argv[1]).resolve(strict=True)
    require(project.is_dir() and project.suffix == ".logicx" and sys.argv[2], "Expected a saved copy and region")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"), "Logic")
    client = cb.AX(app.processIdentifier())
    try:
        print(json.dumps(observe(client, project, sys.argv[2]), ensure_ascii=False))
    finally:
        client.close()
