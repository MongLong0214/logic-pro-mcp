#!/usr/bin/env python3
"""Read the Korean four-track fixture with the Event List visible in Arrange.

Run first with the third header selected and the fourth track's only MIDI
region selected. Repeat after showing hidden tracks and after reselecting
the same region. This observer does not change the selection or view.
"""
import json
import pathlib
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge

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
        if role in ("AXCell", "AXRow"):
            return
        read = ax.elements(item, "AXChildren")
        if read["status"] in (-25205, -25212):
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

    win = only(windows())
    require(owned(win), "Wrong project")
    nodes = list(walk(win))

    def find(role, name):
        return only(e for e in nodes if value(e, "AXRole") == role and value(e, "AXDescription") == name)

    rail = find("AXGroup", "트랙 헤더")
    headers = [e for e in children(rail) if value(e, "AXRole") == "AXLayoutItem"]
    labels = [value(e, "AXDescription") for e in headers]
    content = find("AXGroup", "트랙 콘텐츠")
    areas = children(content)
    workspace = ax.copy(content, "AXParent")[1]
    require(workspace and value(workspace, "AXRole") == "AXScrollArea", "Missing track viewport")
    scroll = {}
    for bar in children(workspace):
        if value(bar, "AXRole") != "AXScrollBar":
            continue
        axis = value(bar, "AXOrientation")
        require(axis and axis not in scroll, "Ambiguous axis")
        scroll[axis] = {"enabled": value(bar, "AXEnabled"), "value": value(bar, "AXValue")}
    require(set(scroll) == {"AXVerticalOrientation", "AXHorizontalOrientation"}, "Missing scroll axes")
    require(len(headers) == 4 and all(labels) and len(set(labels)) == 4, "Wrong fixture")
    require(len(areas) >= len(labels) and all(value(a, "AXRole") == "AXLayoutArea" for a in areas),
            "Unexpected track area layout")
    require([value(a, "AXDescription") for a in areas[:len(labels)]] == labels, "Track labels disagree")
    # A trailing empty area does not describe a track. Record its status without
    # interpreting a failed description read as an empty name or an absent lane.
    extra_statuses = [ax.value(a, "AXDescription")["status"] for a in areas[len(labels):]]

    def lane_items(area):
        read = ax.elements(area, "AXChildren")
        if read["status"] == -25212 and not children(area, "AXSelectedChildren"):
            return []
        require(read["status"] == 0 and read["elements"] is not None, "Unreadable lane")
        return read["elements"]

    region = only(e for area in areas for e in lane_items(area))
    parent = ax.copy(region, "AXParent")[1]
    owner = only(i for i, area in enumerate(areas) if ax.same(area, parent))
    require(owner < len(labels), "Selected region is outside the track rail")
    selections = [children(a, "AXSelectedChildren") for a in areas]
    selected = [e for items in selections for e in items]
    require(not selected or (len(selections[owner]) == 1 and ax.same(only(selected), region)),
            "Selection does not belong to this region")
    require(value(region, "AXSelected") == bool(selected), "Selection flags disagree")
    path_text = value(find("AXStaticText", "리전 경로"), "AXValue")
    name = value(region, "AXDescription")
    table = only(e for e in nodes if value(e, "AXRole") == "AXTable")
    rows = children(table, "AXRows")
    header = only(children(rail, "AXSelectedChildren"))
    result = {
        "selected_header": only(i + 1 for i, h in enumerate(headers) if ax.same(h, header)),
        "region_parent_track": labels.index(value(parent, "AXDescription")) + 1,
        "extra_area_description_statuses": extra_statuses,
        "workspace": scroll,
        "selected_children_by_area": [len(items) for items in selections],
        "event_list_path_matches_region": bool(name) and path_text == name,
        "displayed_count": value(find("AXStaticText", "항목 수"), "AXValue"),
        "row_count": len(rows),
    }
    require(owned(win) and ax.same(only(windows()), win), "Project changed")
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
