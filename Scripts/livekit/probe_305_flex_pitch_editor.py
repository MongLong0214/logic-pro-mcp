#!/usr/bin/env python3
"""Inspect a selected Korean audio region in a separate Audio Track Editor.

Use the saved disposable four-track project after preparing Flex Pitch.
This reads AXChildren, retains failure statuses and checks the region twice.
A visible mode and matching hierarchy alone cannot certify analysis or notes.
"""
import collections
import ctypes
import json
import os
import pathlib
import re
import sys
import urllib.parse

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1] / "verify"))
from live import cfbridge as cb
from logic_live_ax import label, matches

FILE_SCHEME = "file"
Node = collections.namedtuple("Node", "item role status children attributes")


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def only(items, label):
    items = list(items)
    require(len(items) == 1, f"Expected one {label}, found {len(items)}")
    return items[0]


def project_url(text, path):
    parsed = urllib.parse.urlsplit(text or "")
    return (parsed.scheme == FILE_SCHEME and parsed.netloc in ("", "localhost") and not parsed.query
            and not parsed.fragment and urllib.parse.unquote(parsed.path).rstrip("/") == str(path))


def has_position(sentence):
    # This Korean fixture reports whole bars or bars and beats. Require
    # both endpoints and the complete measured sentence, including its end.
    endpoint = r"[0-9]+\s+마디\s+(?:[0-9]+\s+비트\s+)?"
    for template in label("regionBarsSentence")[1]:
        if template.count("%@") == 2 and re.fullmatch(re.escape(template).replace("%@", endpoint), sentence):
            return True
    return False


def children_result(result):
    if result["status"] == 0:
        require(result["elements"] is not None, "Malformed child array")
        return result["elements"]
    require(result["status"] in cb.AX_ANSWERS, "Unresolved AXChildren error")
    return None


def attribute_names(ax, element):
    read = ax.ax.AXUIElementCopyAttributeNames
    read.argtypes = (ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p))
    ref = ctypes.c_void_p()
    require(read(element, ctypes.byref(ref)) == 0 and ref.value, "Missing attribute names")
    try:
        return sorted(cb.to_python(ref.value))
    finally:
        ax.cf.CFRelease(ref)


def observe(ax, project, region_name):
    def value(item, key):
        r = ax.value(item, key)
        require(r["status"] in (cb.AX_SUCCESS, *cb.AX_ANSWERS), f"Unreadable {key}")
        return r["value"]

    def role(item):
        kind = value(item, "AXRole")
        require(kind and kind not in ("AXSheet", "AXDialog"), "Dialog or missing role")
        return kind

    def census(root, arrange=False):
        entries = {}
        visited = 0

        def visit(item, path):
            nonlocal visited
            depth = len(path)
            # Filtered Arrange nodes still cost a host read.
            require(depth <= 24 and visited < 1500, "Observation budget exceeded")
            visited += 1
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
            attributes = () if arrange else tuple(attribute_names(ax, item))
            if children is not None:
                children = tuple(children)
            entries[path] = Node(item, kind, result["status"], children, attributes)
            if children is not None:
                for index, child in enumerate(children):
                    visit(child, path + (index,))

        visit(root, ())
        return entries

    def package_identity():
        try:
            require(project.suffix == ".logicx" and project.is_dir() and not project.is_symlink(),
                    "Project package changed")
            return project.lstat()
        except OSError as error:
            raise RuntimeError("Project package changed") from error

    package = package_identity()

    def check_windows():
        result = ax.elements(ax.app, "AXWindows")
        require(result["status"] == 0 and result["elements"] is not None, "Unreadable windows")
        windows = [w for w in result["elements"] if role(w) != "AXHelpTag"]
        require(len(windows) == 2 and all(role(w) == "AXWindow" and project_url(value(w, "AXDocument"), project)
                                          for w in windows), "Expected two windows on the same saved copy")
        main = [(w, value(w, "AXMain")) for w in windows]
        require(all(isinstance(state, bool) for _, state in main), "Unreadable main window state")
        editor = only((w for w, state in main if state), "main editor")
        arrange = only((w for w in windows if not ax.same(editor, w)), "Arrange window")
        require(os.path.samestat(package, package_identity()), "Project package changed")
        return arrange, editor

    def capture():
        arrange, editor = check_windows()
        tracks = census(arrange, arrange=True)
        tree = census(editor)
        # Classify the same reading for both purposes. An intervening
        # noValue must not erase a competing contents group or rail.
        groups = [(path, node, value(node.item, "AXDescription"))
                  for path, node in tracks.items() if node.role == "AXGroup"]
        rail = only((node for _, node, title in groups if matches(title, "trackHeadersDescription")),
                    "Arrange rail")
        contents = only((path for path, _, title in groups if matches(title, "trackContentExplicit")),
                        "track contents")
        headers = rail.children
        require(headers and len(headers) == 4 and all(role(h) == "AXLayoutItem" for h in headers),
                "Unexpected fixture")
        selected = children_result(ax.elements(rail.item, "AXSelectedChildren"))
        require(selected and len(selected) == 1 and ax.same(selected[0], headers[0]), "Wrong selected track")
        require(not any(ax.same(item, prior) for i, item in enumerate(headers) for prior in headers[:i]),
                "Repeated track header")

        def unique_track_label():
            labels = [value(h, "AXDescription") for h in headers]
            require(all(isinstance(name, str) and name.strip() for name in labels)
                    and labels.count(labels[0]) == 1, "Ambiguous track")
            return labels[0]

        label = unique_track_label()

        def audio_position(item):
            position, marker, _ = (value(item, "AXHelp") or "").partition("오디오 리전")
            return position.rstrip(" ,") if marker else None

        def region(entries, scope=None):
            candidates = []
            lane_labels = {}
            for path, node in entries.items():
                if node.role != "AXLayoutItem" or len(path) < 2:
                    continue
                if scope is not None and path[:-2] != scope:
                    continue
                lane = entries[path[:-1]]
                if lane.role != "AXLayoutArea":
                    continue
                if lane.item not in lane_labels:
                    lane_labels[lane.item] = value(lane.item, "AXDescription")
                if lane_labels[lane.item] != label:
                    continue
                if value(node.item, "AXDescription") != region_name or value(node.item, "AXSelected") is not True:
                    continue
                position = audio_position(node.item)
                if position is None:
                    continue
                status, parent = ax.copy(node.item, "AXParent")
                require(status == 0 and parent and ax.same(parent, lane.item), "Region parent changed")
                candidates.append((path, node, position))
            return only(candidates, "selected audio region")

        source_path, source, source_position = region(tracks, contents)
        require(source_path[-2] == 0, "Unexpected source lane for track one")
        source_lane = tracks[source_path[:-1]]
        path, clip, editor_position = region(tree)
        require(has_position(source_position) and source_position == editor_position,
                "Missing or conflicting region positions")
        # A different region name does not rule out a multi-selection.
        # Check direct region siblings on both sides of the control reads.
        def check_siblings():
            for lane, target in ((source_lane, source), (tree[path[:-1]], clip)):
                for child in lane.children:
                    if not ax.same(child, target.item) and role(child) == "AXLayoutItem":
                        require(value(child, "AXSelected") is False, "Ambiguous region selection")

        check_siblings()
        popups = ((n.item, value(n.item, "AXValue")) for n in tree.values() if n.role == "AXPopUpButton")
        mode, mode_value = only(((e, v) for e, v in popups if v == "Flex Pitch"), "Flex Pitch mode")
        show = only((n.item for n in tree.values() if n.role == "AXCheckBox"
                     and (value(n.item, "AXHelp") or "").startswith("Flex 보기/가리기")), "Flex view")
        show_value = value(show, "AXValue")
        require(type(show_value) in (int, bool) and show_value == 1
                and value(mode, "AXEnabled") is True, "Inactive Flex controls")
        require(clip.children is not None, "Unreadable editor region children")
        # Reading the editor controls can outlast a change in selection
        # without replacing either window or either region.
        # Detached regions can retain AXSelected. Check both sides of
        # each relationship after the control reads using the original lane.
        for node, lane in ((source, source_lane), (clip, tree[path[:-1]])):
            status, parent = ax.copy(node.item, "AXParent")
            members = children_result(ax.elements(lane.item, "AXChildren"))
            require(status == 0 and parent and ax.same(parent, lane.item) and members
                    and sum(ax.same(node.item, child) for child in members) == 1
                    and len(members) == len(lane.children)
                    and all(ax.same(a, b) for a, b in zip(members, lane.children)),
                    "Region attachment changed during editor observation")
            require(value(lane.item, "AXDescription") == label
                    and value(node.item, "AXDescription") == region_name
                    and audio_position(node.item) == source_position,
                    "Region identity changed during editor observation")
        # A sibling can acquire the selected name without moving track one.
        current_headers = children_result(ax.elements(rail.item, "AXChildren"))
        require(current_headers and len(current_headers) == len(headers)
                and all(ax.same(a, b) for a, b in zip(current_headers, headers))
                and unique_track_label() == label, "Changing editor observation on track one")
        members = children_result(ax.elements(tracks[contents].item, "AXChildren"))
        require(members and ax.same(members[0], source_lane.item)
                and not any(ax.same(child, source_lane.item) for child in members[1:]),
                "Changing editor observation on track one")
        check_siblings()
        final_selection = children_result(ax.elements(rail.item, "AXSelectedChildren"))
        require(final_selection and len(final_selection) == 1 and ax.same(final_selection[0], selected[0])
                and value(source.item, "AXSelected") is True and value(clip.item, "AXSelected") is True,
                "Selection changed during editor observation")
        current = check_windows()
        require(ax.same(arrange, current[0]) and ax.same(editor, current[1]), "Context changed")
        context = [arrange, editor, rail.item, tracks[contents].item, selected[0],
                   source_lane.item, source.item, clip.item, mode, show]
        readings = (label, source_position, path, show_value, mode_value)
        return context, readings, tree

    first, readings, tree = capture()
    second, repeated, other = capture()
    require(all(ax.same(x, y) for x, y in zip(first, second)) and readings == repeated
            and tree.keys() == other.keys(), "Changing editor observation")
    # Every child is visited at its parent's path plus its array index. Matching
    # references at each path also checks child order, even for identical roles.
    for path, node in tree.items():
        peer = other[path]
        require(ax.same(node.item, peer.item) and node.role == peer.role and node.status == peer.status
                and node.attributes == peer.attributes, f"Changing editor observation at {path}")

    _, _, path, show_value, mode_value = readings
    clip = tree[path]
    names = collections.Counter(node.attributes for node in tree.values())
    return {"stable_observations": 2, "editor": {
        "track_one_based": 1, "source_selected": True, "editor_selected": True,
        "matching_position_text": True, "region_identity_proven": False,
        "flex_view": show_value, "mode": mode_value,
        "editor_roles": collections.Counter(n.role for n in tree.values()),
        "editor_child_status_counts": collections.Counter(str(n.status) for n in tree.values()),
        "region_child_roles": [tree[path + (i,)].role for i in range(len(clip.children))],
        "region_attributes": list(clip.attributes),
        "editor_attribute_sets": [{"attributes": list(keys), "count": n} for keys, n in sorted(names.items())],
        "traversal_limit_hit": False, "analysis_completion_from_editor": None, "notes": None,
    }}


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
