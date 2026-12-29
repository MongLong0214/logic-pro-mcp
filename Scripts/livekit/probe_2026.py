#!/usr/bin/env python3
"""English Logic, no documents open. Run under LIVE.lock on the disposable R11 copy."""
from contextlib import ExitStack
import time

from probe_1586 import run
from probe_slot_kinds import owned, require
from recipe_runner import wait_for

MODES = ("Single", "Tracks", "All")
TYPES = ("Audio", "Inst", "Aux", "Bus", "Input", "Output", "Master/VCA", "MIDI")
PANES = ("mixer", "inspector", "listEditors")
CHECKS = ["folded-menu", "rename", "mute", "solo", "arm", "arm_only", "inverse", "filter-off-refusal"]
POINTS = [layout + "-" + check for layout in ("partial", "full") for check in CHECKS] + ["ambiguous-target"]


def check_marks(rows, midi, visible=None):
    expected = {"Tracks", *TYPES}
    if not midi:
        expected.remove("MIDI")
    marks = {}
    for title, status, mark in rows:
        require(title in MODES + TYPES and title not in marks, f"unexpected menu {rows}")
        require((status == 0 and mark in (None, "", "✓")) or (status == -25212 and mark is None),
                f"unreadable {title} mark {status} {mark!r}")
        marks[title] = bool(mark)
    if visible is not None:
        require(visible == "Tracks", f"unexpected visible mode {visible}")
        if set(marks) == set(TYPES):
            marks.update({key: key == visible for key in MODES})
    require(set(marks) == set(MODES + TYPES) and {k for k, v in marks.items() if v} == expected,
            f"expected Tracks and filters {sorted(expected)}, saw {marks}")


def pane(it, key, visible):
    button = it.pane(key, owned(it))
    value = it.get(button, "AXValue") if button else None
    require(value in (0, 1), f"{key} unreadable")
    if value != visible:
        it.ax.perform(button, "AXPress")
        require(wait_for(lambda: it.get(it.pane(key), "AXValue"), lambda v: v == visible, 3) == visible,
                f"{key} did not reach {visible}")
    return value


def visible_mode(groups, layout):
    if layout == "partial" and groups == [[("Single", 0), ("Tracks", 1), ("All", 0)]]:
        return "Tracks"
    if layout == "full" and not groups:
        return None
    raise ValueError(f"expected {layout}, observed {groups}")


def toolbar(it):
    window = owned(it)
    require(all(it.get(it.pane(k, window), "AXValue") == 1 for k in PANES), "required pane closed")
    area = it.mixer_area()
    owner = it.get(area, "AXParent")
    bar, = [e for e in it.ax.children(owner) if it.get(e, "AXRole") == "AXGroup"
            and it.L.matches(it.get(e, "AXDescription"), "mixerNamedElement")]
    controls = it.ax.children(bar)
    buttons = [c for c in controls if it.get(c, "AXRole") == "AXMenuButton"
               and not it.get(c, "AXDescription") and not it.get(c, "AXTitle")]
    groups = [it.ax.children(c) for c in controls if it.get(c, "AXRole") in ("AXGroup", "AXRadioGroup")]
    roles = [[it.get(m, "AXRole") for m in g] for g in groups]
    modes = [[(it.get(m, "AXDescription"), it.get(m, "AXValue")) for m in g]
             for g, r in zip(groups, roles) if "AXRadioButton" in r
             and (len(g) != 2 or any(it.get(m, "AXDescription") in MODES for m in g))]
    it.note(layout=it.fold_layout, window=it.ax.frame(window), mixer=it.ax.frame(area),
            groups=roles, visible_modes=modes, menus=len(buttons))
    if len(buttons) != 1 or any("AXCheckBox" in g for g in roles):
        return None
    try:
        visible = visible_mode(modes, it.fold_layout)
    except ValueError:
        return None
    return [buttons[0], bar, owner, area], visible


def narrow(it, cleanup):
    import objc
    from Foundation import NSBundle
    window = owned(it)
    size = it.get(window, "AXSize")
    require(size is not None, "unreadable original size")
    _, _, width, height = it.ax.frame(window)
    if toolbar(it):
        return
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api,
                             [("AXValueCreate", b"@In^{CGSize=dd}")])

    def restore():
        require(owned(it) == window, "window changed")
        it.ax.set(window, "AXSize", size)
        require(wait_for(lambda: it.ax.frame(window)[2:], lambda s: s == (width, height), 3)
                == (width, height), "window size not restored")

    cleanup.callback(restore)
    widths = (1920, 1820, 1720, 1620, 1520, 1420, 1320) if it.fold_layout == "partial" else (1440, 1220, 1060)
    for w in widths:
        if w != width:
            require(owned(it) == window, "window changed")
            it.ax.set(window, "AXSize", api["AXValueCreate"](2, (w, height)))
            if wait_for(lambda: toolbar(it), bool, 2):
                return
    raise RuntimeError(f"could not obtain {it.fold_layout} folded layout")


def menu(it, midi=True, toggle=False):
    layout = toolbar(it)
    require(layout and it.front() == it.L.LOGIC_BUNDLE, "lost folded Mixer")

    hosts, visible = layout

    def menus():
        result = []
        for host in hosts:
            for child in it.ax.children(host):
                if it.get(child, "AXRole") == "AXMenu" and child not in result:
                    result.append(child)
        return result

    require(not menus(), "menu already open")
    it.ax.perform(hosts[0], "AXPress")
    root, = wait_for(menus, bool, 3)
    try:
        items = [(it.get(c, "AXTitle"), c) for c in it.ax.children(root) if it.get(c, "AXTitle")]
        read = it.ax.f["AXUIElementCopyAttributeValue"]
        rows = [(t, *read(c, "AXMenuItemMarkChar", None)) for t, c in items]
        it.note(folded_menu=rows)
        check_marks(rows, midi, visible)
        if toggle:
            item = dict(items)["MIDI"]
            require(menus() == [root] and it.get(item, "AXEnabled") == 1, "lost MIDI filter")
            it.ax.perform(item, "AXPress")
            wait_for(menus, lambda v: not v, 2)
    finally:
        if menus() == [root]:
            it.ax.perform(root, "AXCancel")
        require(not wait_for(menus, lambda v: not v, 3), "folded menu still open")


def check_tracks(it, expected=None, *, ambiguous=False):
    rows = [{k: t.get(k) for k in ("name", "mute", "solo", "armed")} for t in it.snapshot()["tracks"]]
    names = [t["name"] for t in rows]
    strips = [s["name"] for s in it.strips()]
    it.note(ax_tracks=rows, strips=strips)
    # Beside a soloed track the Mute box of the silenced ones blinks: it reads -1 in one walk and 0 in the next.
    if any(t["solo"] == 1 for t in rows):
        for t in rows:
            if t["mute"] == -1 and t["solo"] == 0:
                t["mute"] = 0
    require(len(rows) == 4 and all(names) and len(set(names)) == (3 if ambiguous else 4) and strips[:4] == names
            and all(t[k] in (0, 1) for t in rows for k in ("mute", "solo", "armed")),
            f"incomplete track proof {rows}, strips {strips}")
    require(expected is None or rows == expected, f"expected {expected}, observed {rows}")
    return rows


def measure(it, passed):
    require(it.locale() == "en-US", "requires English Logic")
    it.start()
    with ExitStack() as cleanup:
        for key in PANES:
            old = pane(it, key, 1)
            cleanup.callback(pane, it, key, old)
        for layout in ("partial", "full"):
            it.fold_layout = layout
            with ExitStack() as restore:
                narrow(it, restore)
                cycle(it, passed)
    passed.add("ambiguous-target")


def cycle(it, passed):
    menu(it)
    initial = check_tracks(it)
    passed.add(it.fold_layout + "-folded-menu")

    def guard(expected, midi=True):
        menu(it, midi)
        owned(it)
        require(all(it.get(it.pane(k), "AXValue") == 0 for k in ("play", "record")), "transport active")
        check_tracks(it, expected)

    def change(op, index, before, after):
        guard(before)
        params = dict(index=index)
        if op == "rename":
            params["name"] = after[index]["name"]
        elif op != "arm_only":
            params["enabled"] = bool(after[index]["armed" if op == "arm" else op])
        reply, refused = it.call("tracks." + op, params)
        until = time.monotonic() + 4
        while True:
            try:
                check_tracks(it, after)
                break
            except (ValueError, RuntimeError):
                if time.monotonic() >= until:
                    raise
                time.sleep(.1)
        menu(it)
        require(not refused and reply.get("state") == "A", f"{op} not verified: {reply}")

    for op in ("rename", "mute", "solo"):
        index = int(0 in it.read_tracks_selected())
        key = "name" if op == "rename" else op
        value = "Narrow 2026" if op == "rename" else 1 - initial[index][key]
        changed = initial.copy()
        changed[index] = dict(initial[index], **{key: value})
        change(op, index, initial, changed)
        passed.add(it.fold_layout + "-" + op)
        change(op, index, changed, initial)

    require(not any(t["armed"] for t in initial), f"expected unarmed R11: {initial}")
    first = int(0 in it.read_tracks_selected())
    second = 1 - first
    one = [dict(t, armed=int(i == first)) for i, t in enumerate(initial)]
    other = [dict(t, armed=int(i == second)) for i, t in enumerate(initial)]
    change("arm", first, initial, one)
    passed.add(it.fold_layout + "-arm")
    change("arm_only", second, one, other)
    passed.add(it.fold_layout + "-arm_only")
    change("arm_only", first, other, one)
    change("arm", first, one, initial)
    passed.add(it.fold_layout + "-inverse")

    # R11 has no external MIDI strip. An unchecked MIDI row leaves the
    # same names and ordinals, so mere presence of the popup cannot pass.
    menu(it, toggle=True)
    try:
        guard(initial, False)
        selected, = it.read_tracks_selected()
        index = int(selected == 0)
        area = it.mixer_area()
        highlighted = it.get(area, "AXSelectedChildren")
        require(highlighted and len(highlighted) == 1, "ambiguous initial Mixer selection")
        reply, refused = it.call("tracks.rename", dict(index=index, name="Must refuse 2026"))
        guard(initial, False)
        require(it.read_tracks_selected() == [selected] and area == it.mixer_area()
                and it.get(area, "AXSelectedChildren") == highlighted, "selection changed on refusal")
        require(refused and reply.get("state") == "C" and reply.get("write_attempted") is False
                and "mixer_type_filter_off" in str(reply), f"wrong refusal {reply}")
    finally:
        menu(it, False, toggle=True)
    guard(initial)
    passed.add(it.fold_layout + "-filter-off-refusal")
    if it.fold_layout == "full":
        # Last fixture edit. Close without saving rather than write through
        # a mapping that has just become ambiguous.
        selected, = it.read_tracks_selected()
        source = int(selected == 0)
        duplicate = initial.copy()
        duplicate[source] = dict(initial[source], name=initial[1-source]["name"])
        guard(initial)
        it.call("tracks.rename", dict(index=source, name=duplicate[source]["name"]))
        names = [t["name"] for t in duplicate]
        require(it.settle("tracks", lambda v: v == names) == names, "duplicate setup failed")
        menu(it)
        check_tracks(it, duplicate, ambiguous=True)
        area = it.mixer_area()
        highlighted = it.get(area, "AXSelectedChildren")
        selected, = it.read_tracks_selected()
        require(highlighted and len(highlighted) == 1, "unreadable Mixer selection")
        index = int(selected == 0)
        reply, refused = it.call("tracks.rename", dict(index=index, name="Twin 2026"))
        menu(it)
        # Two tracks of one name: refuse without a change, or prove the pair (#2012) and rename exactly that one.
        if refused:
            check_tracks(it, duplicate, ambiguous=True)
            require(reply.get("state") == "C" and reply.get("write_attempted") is False
                    and "mixer_view_folded_and_names_not_unique" in str(reply), f"wrong refusal {reply}")
            require(it.read_tracks_selected() == [selected] and area == it.mixer_area()
                    and it.get(area, "AXSelectedChildren") == highlighted, "selection changed on refusal")
        else:
            renamed = duplicate.copy()
            renamed[index] = dict(duplicate[index], name="Twin 2026")
            check_tracks(it, renamed)
            require(reply.get("state") == "A", f"not verified {reply}")


if __name__ == "__main__":
    raise SystemExit(run(POINTS, measure))
