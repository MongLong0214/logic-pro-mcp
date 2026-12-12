#!/usr/bin/env python3
"""Read a Chord Track observation on a Korean or English disposable fixture.

Show the Chord Track and select only the fixture's MIDI region on track four.
Compare two captures around a separate, supervised action. A button status,
an empty child list, or a displayed menu title cannot verify a chord edit.
"""
import json
import pathlib
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def only(values, label):
    items = list(values)
    require(len(items) == 1, f"Expected one {label}, found {len(items)}")
    return items[0]


def measure(ax, path):
    def value(element, name):
        read = ax.value(element, name)
        require(read["status"] in (cfbridge.AX_SUCCESS, *cfbridge.AX_ANSWERS), f"Unreadable {name} ({read['status']})")
        return read["value"]

    def role(element):
        kind = value(element, "AXRole")
        require(kind and kind not in ("AXSheet", "AXDialog"), "Unknown role or open dialog")
        return kind

    def children(element, name="AXChildren"):
        read = ax.elements(element, name)
        require(read["status"] == 0 and read["elements"] is not None, f"Unreadable {name} ({read['status']})")
        return read["elements"]

    def walk(element, depth=0):
        require(depth < 24, "Tree exceeds measurement depth")
        kind = role(element)
        yield element
        if kind in ("AXRow", "AXCell", "AXTable"):
            return
        read = ax.elements(element, "AXChildren")
        if read["status"] in cfbridge.AX_ANSWERS:
            require(kind not in ("AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup"), "Missing subtree")
            return
        require(read["status"] == 0 and read["elements"] is not None, "Tree traversal failed")
        for item in read["elements"]:
            yield from walk(item, depth + 1)

    def window():
        win = only((w for w in children(ax.app, "AXWindows") if role(w) != "AXHelpTag"), "project")
        doc = urllib.parse.urlsplit(value(win, "AXDocument") or "")
        require(doc.scheme == "file" and doc.netloc in ("", "localhost") and not doc.query
                and not doc.fragment and urllib.parse.unquote(doc.path).rstrip("/") == str(path)
                and value(win, "AXMain"), "Wrong document")
        return win

    win = window()

    def capture():
        nodes = list(walk(win))

        contents = only((e for e in nodes if role(e) == "AXGroup"
                         and value(e, "AXDescription") in ("트랙 콘텐츠", "Tracks contents")), "track contents")
        tracks_areas = children(contents)

        def find(kind, names):
            return only((e for e in nodes if role(e) == kind
                         and not any(ax.same(e, a) for a in tracks_areas)
                         and value(e, "AXDescription") in names), kind)

        lane = find("AXLayoutArea", ("코드 트랙", "Chord Track"))
        control = find("AXButton", ("코드 생성", "Create Chord"))
        rail = find("AXGroup", ("트랙 헤더", "Track Headers"))
        tracks = children(rail)
        require(len(tracks) == 4 and all(role(h) == "AXLayoutItem" for h in tracks), "Expected four tracks")
        labels = [value(h, "AXDescription") for h in tracks]
        require(all(labels) and len(set(labels)) == 4, "Ambiguous track labels")
        header = only(children(rail, "AXSelectedChildren"), "selected header")
        selected = only((i + 1 for i, h in enumerate(tracks) if ax.same(h, header)), "header index")
        region = only((e for e in walk(contents) if role(e) == "AXLayoutItem" and value(e, "AXSelected")
                       and "MIDI" in (value(e, "AXHelp") or "")), "selected MIDI region")
        area = ax.copy(region, "AXParent")[1]
        require(area and role(area) == "AXLayoutArea"
                and ax.same(only(children(area, "AXSelectedChildren"), "owner selection"), region),
                "MIDI region parent disagrees")
        owner = only((i + 1 for i, title in enumerate(labels) if title == value(area, "AXDescription")), "owner")
        require((selected, owner) == (3, 4), "Unexpected selection")
        enabled = value(control, "AXEnabled")
        require(isinstance(enabled, bool), "Missing button state")
        read = ax.elements(lane, "AXChildren")
        result = {"selected_header": selected, "region_owner": owner, "create_enabled": enabled,
                  "children_status": read["status"], "child_roles": None,
                  "observed_popovers": sum(role(e) == "AXPopover" for e in nodes)}
        if read["status"] == 0:
            require(read["elements"] is not None, "Invalid child list")
            result["child_roles"] = [role(item) for item in read["elements"]]
        require(ax.same(win, window()), "Project changed")
        return (lane, control, region), result

    first, before = capture()
    second, after = capture()
    require(all(ax.same(a, b) for a, b in zip(first, second)) and before == after, "Observation changed")
    return {"first": before, "second": after}


if __name__ == "__main__":
    from AppKit import NSRunningApplication

    project = pathlib.Path(sys.argv[1]).resolve(strict=True)
    require(project.is_dir() and project.suffix == ".logicx", "Expected a project package")
    app = only(NSRunningApplication.runningApplicationsWithBundleIdentifier_("com.apple.logic10"), "desktop Logic")
    client = cfbridge.AX(app.processIdentifier())
    try:
        print(json.dumps(measure(client, project), indent=2))
    finally:
        client.close()
