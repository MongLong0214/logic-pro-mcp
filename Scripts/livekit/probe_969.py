#!/usr/bin/env python3
"""Under LIVE.lock, with no documents open. Texts come from Apple's table for the running language.

Each phase reopens the disposable R11 copy and discards its edits.
"""
import argparse
import functools
import json
import re
import shutil
import signal
import subprocess
import traceback
import time
from pathlib import Path

from probe_slot_kinds import area, owned, require, select_mode
from recipe_runner import FIXTURE, Live, wait_for


def settled_read(read, limit=3):
    """Retry only observations during AX redraw. Never repeat the preceding edit."""
    deadline = time.monotonic() + limit
    while True:
        try:
            return read()
        except (ValueError, IndexError, RuntimeError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(.1)


@functools.lru_cache(maxsize=None)
def table(locale):
    """Logic's own strings: a folder's strip is named with "Sub", which is "서브", "SuB" or "Inferior" elsewhere."""
    lang = locale.replace("-", "_") if locale.startswith("zh") else locale.split("-")[0]
    path = f"/Applications/Logic Pro.app/Contents/Frameworks/Logic.framework/Resources/{lang}.lproj/Localizable.strings"
    return json.loads(subprocess.run(["plutil", "-convert", "json", "-o", "-", path],
                                     check=True, capture_output=True, timeout=30).stdout)


def region_bars(words, help_text):
    bar = r"\s*(\d+)\s*(?:" + "|".join(re.escape(words[k]) for k in ("bars", "bar")) + r")\s*"
    parts = words["Region starts at %@ and ends at %@"].split("%@")
    found = re.match(bar.join(re.escape(part.strip()) for part in parts), help_text)
    require(found, f"cannot read exact region bar range: {help_text}")
    return [int(n) for n in found.groups()]


def observe_legend(it, passed):
    words = table(it.locale())

    def controls_for_stage():
        groups = []
        for node, _ in it.ax.walk(owned(it), 12):
            if it.get(node, "AXRole") != "AXGroup":
                continue
            children = it.ax.children(node)
            if any(it.get(c, "AXRole") == "AXCheckBox" and
                   (it.get(c, "AXDescription") or "").split("   ")[0] ==
                   words["Show/Hide Global Tracks"] for c in children):
                groups.append(children)
        controls, = groups
        facts = [dict(role=it.get(c, "AXRole"), description=it.get(c, "AXDescription"),
                      value=it.get(c, "AXValue")) for c in controls]
        return facts

    def sample(stage):
        def read():
            facts = controls_for_stage()
            values = [c["value"] for c in facts if c["role"] == "AXCheckBox"
                      and it.L.matches((c["description"] or "").split("   ")[0], "trackHiddenViewControl")]
            if stage == "after-hide-selected":
                require(values == [0], f"hidden control not ready: {facts}")
            return facts, values

        facts, values = settled_read(read)
        it.note(legend=stage, controls=facts)
        print("LEGEND", stage, json.dumps(facts, ensure_ascii=False, default=str), flush=True)
        return values

    require(sample("initial") == [], "fixture already has hidden tracks")
    before = it.read_tracks()
    selected, = it.read_tracks_selected()
    require(len(before) == 4 and it.get(it.pane("play"), "AXValue") == 0, "expected stopped R11")
    track, = [c for c in it.ax.children(it.get(it.app(), "AXMenuBar"))
              if it.L.matches(it.get(c, "AXTitle"), "trackMenuBar")]
    hide, = [c for menu in it.ax.children(track) for c in it.ax.children(menu)
             if it.get(c, "AXTitle") == words["Hide/Show Selected Tracks"]]
    owned(it)
    require(it.get(hide, "AXEnabled") and it.read_tracks_selected() == [selected], "selection changed")
    it.ax.perform(hide, "AXPress")
    expected = before[:selected] + before[selected+1:]
    observed = it.settle("tracks", lambda names: names == expected)
    require(sample("after-hide-selected") == [0] and observed == expected,
            f"unexpected hidden-track state {observed}")
    passed.add("hidden-track-legend")


def failure(it, error):
    frames = traceback.extract_tb(error.__traceback__)
    frame = next((f for f in reversed(frames) if Path(f.filename).name == Path(__file__).name), frames[-1])
    seen = it.window_evidence()
    it.note(error=str(error), frames=traceback.format_list(frames), window=seen)
    return f"{frame.filename}:{frame.lineno} {type(error).__name__} {error} window={json.dumps(seen, ensure_ascii=False, default=str)}"


def observe_move_surface(it, headers):
    """Record native capabilities only. Never invoke a candidate action."""
    import objc
    from Foundation import NSBundle
    api = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), api, [
        ("AXUIElementCopyActionNames", b"i@o^@"), ("AXUIElementCopyAttributeNames", b"i@o^@"),
        ("AXUIElementIsAttributeSettable", b"i@@o^Z")])

    def inspect(element):
        action_status, actions = api["AXUIElementCopyActionNames"](element, None)
        attribute_status, attributes = api["AXUIElementCopyAttributeNames"](element, None)
        writable = {}
        if attribute_status == 0 and attributes is not None:
            for key in attributes:
                status, value = api["AXUIElementIsAttributeSettable"](element, key, None)
                writable[key] = dict(status=status, settable=bool(value) if status == 0 and value is not None else None)
        return dict(role=it.get(element, "AXRole"), label=it.get(element, "AXDescription"),
                    action_status=action_status, actions=list(actions) if action_status == 0 and actions is not None else None,
                    attribute_status=attribute_status, attributes=writable)

    owned(it)
    target, anchor = headers[3], headers[2]
    rail = it.get(target, "AXParent")
    require(rail and it.get(anchor, "AXParent") == rail and it.headers() == headers, "sibling rail changed")
    # A known checkbox supplies a positive control for action discovery.
    control = next((c for c in it.ax.children(target) if it.get(c, "AXRole") == "AXCheckBox"), None)
    items = dict(rail=rail, target=target, anchor=anchor)
    if control is not None:
        items["control"] = control
    readings = {name: inspect(element) for name, element in items.items()}
    it.note(move_surface=readings, tracks=it.read_tracks(), target_index=3, anchor_index=2)
    require(control is not None and "AXPress" in (readings["control"]["actions"] or []), "AXPress control unread")
    return {name: dict(actions=row["actions"], attribute_status=row["attribute_status"],
                       writable=[key for key, v in row["attributes"].items() if v["settable"]],
                       unread=[key for key, v in row["attributes"].items() if v["settable"] is None])
            for name, row in readings.items() if name != "control"}


def observe_header_menu(it):
    """Census the selected header's context menu on this build. Press no leaf."""
    window = owned(it)
    headers, tracks = it.headers(), it.read_tracks()
    index, = it.read_tracks_selected()
    header = headers[index]
    before = it.strips()

    def roots():
        menus = []
        for item in it.ax.children(header) + it.overlays():
            if isinstance(item, tuple) or it.get(item, "AXRole") != "AXMenu" or item in menus:
                continue
            parent = it.get(item, "AXParent")
            if parent is None or it.get(parent, "AXRole") != "AXMenuItem":
                menus.append(item)
        return menus

    require(not it.overlays() and not roots() and it.front() == it.L.LOGIC_BUNDLE
            and all(it.get(it.pane(key), "AXValue") == 0 for key in ("play", "record"))
            and it.window() == window and it.headers() == headers and it.read_tracks_selected() == [index],
            "expected a stopped project with one selected header and no menu")
    status = it.ax.perform(header, "AXShowMenu")
    menus = wait_for(roots, bool, 2)
    it.note(header_menu_open=status, selected=index, tracks=tracks, roots=len(menus))
    menu, = menus
    rows = []
    try:
        for element, depth in it.ax.walk(menu, 16):
            rows.append(dict(depth=depth, role=it.get(element, "AXRole"),
                             title=it.get(element, "AXTitle"), enabled=it.get(element, "AXEnabled")))
        it.note(header_menu=rows)
    finally:
        cancel = it.ax.perform(menu, "AXCancel")
        closed = not wait_for(it.overlays, lambda pending: not pending, 2) and not roots()
        it.note(header_menu_cancel=cancel, closed=closed)
        require(closed, "header menu did not close")
    require(owned(it) == window and it.headers() == headers and it.read_tracks() == tracks
            and it.read_tracks_selected() == [index] and it.strips() == before,
            "project, order, selection or Mixer changed during header menu inspection")
    items = [row for row in rows if row["role"] == "AXMenuItem"]
    require(items and all(row["role"] and row["depth"] < 16 for row in rows),
            "header menu empty, truncated or unreadable")
    return f'{len(items)} exposed menu items for {tracks[index]}, see header_menu in records.jsonl'


def disclose(it, index, name):
    owned(it)
    strips = [e for e in it.ax.children(area(it)) if it.get(e, "AXRole") == "AXLayoutItem"]
    strip = strips[index]
    require(it.strip(strip)["name"] == name, "stack strip changed")
    switch, = [e for e in it.ax.children(strip) if it.get(e, "AXRole") == "AXButton"
               and it.L.matches(it.get(e, "AXDescription"), "mixerTrackStackSwitch")]
    it.ax.perform(switch, "AXPress")


LEVELS = [-6, -9, -12, -15]


def mark_tracks(it, original):
    def ready():
        require([s["name"] for s in it.strips()[:4]] == original, "marker Mixer not ready")

    for index, level in enumerate(LEVELS):
        settled_read(ready)
        owned(it)
        require(it.get(it.pane("play"), "AXValue") == 0 and it.read_tracks() == original,
                "marker target changed")
        it.call("mixer.set_volume", dict(track=index, level_db=f"{level:.1f}"))

        def marker():
            strips = it.strips()
            require([s["name"] for s in strips[:4]] == original, "marker Mixer changed")
            value = strips[index].get("volume")
            require(value and decibels(value) == level, f"marker {index} expected {level} dB, observed {value}")
            return value

        observed = settled_read(marker)
        it.note(marker=index, requested_db=level, observed=observed)


def decibels(value):
    return float(value.split()[0].replace(",", ".").replace("−", "-"))


def check_markers(stage, order, actual):
    for i, source in enumerate(order):
        if source is None:
            continue
        value = actual[i].get("volume") or ""
        require(value and
                decibels(value) == LEVELS[source],
                f"{stage} row {i} expected source {source}, {LEVELS[source]} dB, saw {actual[i]}")


def measure(it, passed, errors, summing):
    def stack(**params):
        owned(it)
        require(it.get(it.pane("play"), "AXValue") == 0, "transport not stopped")
        _, refused = it.call("tracks.stack", params)
        require(not refused, f"{params} refused, AX tracks {it.read_tracks()}")

    def read_order(expected):
        owned(it)
        names = it.settle("tracks", lambda rows: rows == expected)
        it.note(expected=expected, observed=names)
        require(names == expected, f"AX order {names}, expected {expected}")

    def region(owner):
        clip, = it.regions()
        lane = it.get(clip, "AXParent")
        label = it.get(lane, "AXDescription")
        matching = [h for h in it.headers() if it.get(h, "AXDescription") == label]
        require(label and matching == [owner], f"region owner changed: {label}")
        help_text = it.get(clip, "AXHelp") or ""
        start, end = region_bars(table(it.locale()), help_text)
        require(end > start, f"invalid duration: {help_text}")
        description = it.get(clip, "AXDescription")
        it.note(region=description, owner=label, start_bar=start, duration_bars=end-start, help=help_text)
        return description, start, end-start, help_text

    select_mode(it, "mixerPresentationTracks")
    original = it.settle("tracks", lambda rows: len(rows) == 4 and all(rows))
    require(len(original) == 4 and all(original) and len(set(original)) == 4,
            f"expected the four R11 tracks: {original}")
    # AX objects are rebuilt across disclosure. Give each disposable source
    # an independently readable fader value and follow it through both views.
    headers = it.headers()
    mark_tracks(it, original)

    def verify(stage, order):
        owned(it)
        return settled_read(lambda: snapshot(stage, order))

    def snapshot(stage, order):
        current = it.headers()
        actual = it.strips()
        names = it.read_tracks()
        matched = [[j for j, old in enumerate(headers) if old == h] for h in current]
        it.note(stage=stage, headers=names, original_header_matches=matched, strips=actual, order=order)
        require(len(current) == len(order) == len(names) and [s["name"] for s in actual[:len(order)]] == names,
                f"{stage} rail/Mixer disagree: {names} {actual}")
        check_markers(stage, order, actual)
        require(all(source is None or names[i] == original[source] for i, source in enumerate(order)),
                f"{stage} source order changed: {names}")
        return current, actual

    initial, strips = verify("baseline", list(range(4)))
    if not summing:
        point = "observed-routes-and-regions"

        retained = []
        baseline = None

        def preservation(owner_index, order, folder, *, expanded):
            # Read the region on every transition, even after a Mixer mismatch.
            try:
                def check_region():
                    observed = region(it.headers()[owner_index])
                    require(observed == baseline, f"region changed: {baseline} -> {observed}")

                settled_read(check_region)
            except TimeoutError:
                raise
            except Exception as error:
                errors.setdefault(point, failure(it, error))

            def read_routes():
                actual = it.strips()
                expected = [strips[i] for i in order] + strips[4:] + retained
                extra = not expanded and len(actual) == len(expected) + 1
                if expanded:
                    # In the expanded rail the new main strip precedes the members.
                    expected.insert(1, folder)
                elif extra:
                    # Logic 13.0 can leave the former folder after Master. Accept
                    # only this exact observed strip, once, with no signal path. A strip left
                    # earlier can have the same name: Korean Logic calls every new folder "서브 1".
                    require(folder["input"] is None and folder["output"] is None
                            and not folder["inserts"] and not folder["sends"] and not folder["levels"]
                            and folder["pan"] is None and folder["sliders"] == 1
                            and all(s["name"] != folder["name"] for s in strips)
                            and actual[-1] == folder, f"unexpected Mixer tail: {actual[-1]}, folder: {folder}")
                    expected.append(folder)
                require(len(actual) == len(expected), f"Mixer count {len(actual)}, expected {len(expected)}")
                for i, (before, after) in enumerate(zip(expected, actual)):
                    require(before == after, f"Mixer strip {i} changed: {before} -> {after}")
                return extra

            try:
                if settled_read(read_routes):
                    retained.append(folder)
                    it.note(retained_folder_strips=retained)
                    print("MIXER retained after Flatten", json.dumps(folder, ensure_ascii=False), flush=True)
            except TimeoutError:
                raise
            except Exception as error:
                errors.setdefault(point, failure(it, error))

        try:
            baseline = settled_read(lambda: region(it.headers()[3]))
            require(all(s["output"] for s in strips[:4]), "missing track output")
        except TimeoutError:
            raise
        except Exception as error:
            errors[point] = failure(it, error)
        for inverse in (False, True):
            before = it.read_tracks()
            order = [0, 1, 2, 3] if inverse else [0, 1, 3, 2]
            expected = [original[i] for i in order]
            stack(action="create", kind="folder", indices=[1, 3])
            folded = it.settle("tracks", lambda rows: len(rows) == 3 and all(rows) and rows[::2] == [before[0], before[2]])
            require(len(folded) == 3 and folded[1] and folded[1] not in before
                    and folded[::2] == [before[0], before[2]], f"folded rail {folded}")
            _, closed = verify("folded", [0, None, order[3]])
            disclose(it, 1, folded[1])
            read_order(expected[:1] + [folded[1]] + expected[1:])
            _, expanded = verify("expanded", [0, None] + order[1:])
            passed.add("L3-exact-folder-members")
            preservation(order.index(3) + 1, order, closed[1], expanded=True)
            stack(action="flatten", stack_index=1)
            read_order(expected)
            verify("flattened", order)
            preservation(order.index(3), order, expanded[1], expanded=False)
        # Public Flatten has no compensation receipt. The approved plan
        # owns the inverse. This point only measures the manual round trip.
        passed.add("folder-round-trip")
        if point not in errors:
            passed.add(point)
        return

    stack(action="create", kind="summing", indices=[0, 1])

    def summing_routes():
        names = it.read_tracks()
        actual = it.strips()
        it.note(summing=actual, tracks=names)
        require(names[1:] == original and len(actual) == len(strips)+1
                and [s["name"] for s in actual[:len(names)]] == names, f"summing population {names}")
        bus = actual[0]["input"]
        require(bus and bus.get("kind") == "bus" and actual[1]["output"] == actual[2]["output"] == bus
                and actual[0]["output"] == strips[0]["output"] == strips[1]["output"]
                and sum(s["input"] == bus for s in actual) == 1, f"unexpected bus routing {actual[:3]}")
        require(all(actual[i+1]["sends"] == strips[i]["sends"] for i in range(len(strips))),
                "sends changed during summing")
        return names

    names = settled_read(summing_routes)
    verify("summing", [None, 0, 1, 2, 3])
    disclose(it, 0, names[0])
    read_order(names[:1] + original[2:])
    verify("summing folded", [None, 2, 3])
    disclose(it, 0, names[0])
    read_order(names)
    verify("summing reopened", [None, 0, 1, 2, 3])
    passed.add("L3-one-summing-return")


def mixer_phase(it, phase, passed, errors):
    pending = set()
    failure_in_phase = None
    with it.mixer_for_read():
        try:
            measure(it, pending, errors, phase == "summing")
        except Exception as error:
            failure_in_phase = error
    passed.update(pending)
    if failure_in_phase is not None:
        raise failure_in_phase


def contents(inventory):
    """The saved objects without their numbers. A folder that is made and dissolved numbers later channels, sequences
    and arrangement rows anew (measured 2026-12-29); names, routes, regions and plug-ins are what must stay."""
    from collections import Counter
    plain = Counter()
    def sequence(body):
        # Sequence number and signed arrangement row.
        return body[:8] + bytes(2) + body[10:242] + bytes(2) + body[244:]

    sequences = {slot: sequence(body) for slot, body, *rest in inventory
                 if isinstance(slot, int) and isinstance(body, bytes)}
    channels = {k[1]: k[-1][:16] for k in inventory if k[0] == b"OCuA"}
    for key, count in inventory.items():
        kind, body = key[0], key[1]
        if kind == b"OCuA":
            key = kind, key[3].split(b"\0")[0], key[4]
        elif kind == b"qSvE":
            # Bind the placement to its sequence contents. The row at 20
            # moves and the slot at 32 is local to this save.
            slot = int.from_bytes(body[32:36], "little")
            key = kind, body[:20] + bytes(2) + body[22:32] + bytes(4) + body[36:], sequences.get(slot)
        elif isinstance(kind, int) and isinstance(body, bytes):
            continue  # compared with its placement above
        elif isinstance(kind, int):
            key = "row", body
        else:
            # Sends and plug-ins keep their payload and owning channel.
            key = kind, channels.get(body, body), *key[2:]
        plain[key] += count
    return plain


def lost(before, after):
    return list((contents(before) - contents(after)).elements())


def named(it):
    from measure_969_moves import observe
    from probe_970 import project, stopped
    with project(it, it.seed, "Named"):
        rows, *_ = observe(it, "before-naming")
        stopped(it)
        it.call("tracks.stack", dict(action="create", kind="folder", indices=[0, 1], name="보컬"))
        after, names, *_ = observe(it, "named")
        require(names[0] == after[0]["name"] == "보컬" and after[1:] ==
                [dict(row, depth=int(i < 2)) for i, row in enumerate(rows)], "wrong header or members")


def membership(it):
    from measure_969_moves import observe
    from probe_970 import document, project, stopped
    with project(it, it.seed, "Membership"):
        select_mode(it, "mixerPresentationTracks")
        rows, _, routes, inventory, _ = observe(it, "initial")
        stopped(it)
        it.call("tracks.stack", dict(action="create", kind="folder", indices=[0, 1], name="Room"))
        grouped, names, *_ = observe(it, "initial-folder")
        require(len(names) == 3 and grouped[0]["name"] == "Room", names)
        stopped(it)
        it.call("mixer.set_volume", dict(track=0, level_db="-6.0"))
        it.call("tracks.mute", dict(index=0, enabled=True))
        observe(it, "level-and-mute")
        it.call("system.refresh_cache")
        report, _ = it.call("project.inspect_session", dict(scope="whole_project", domains=["tracks", "color"]))
        ref = report["tracks"]["rows"][0]["track_ref"]
        it.call("tracks.set_color_verified", dict(target_ref=ref, expected_before=grouped[0]["color"],
                                                color=45, confirmed=True, save=True))

        def check(stage, order, count):
            current, _, new_routes, seen, strips = observe(it, stage)
            require(current[0]["name"] == "Room" and current[0]["color"] == 45 and
                    decibels(strips[0]["volume"]) == -6 and it.get(it.mute_box(0), "AXValue") == 1, "header changed")
            require(current[1:] == [dict(rows[i], depth=int(j < count)) for j, i in enumerate(order)], current)
            require(all(new_routes.get(k) == v for k, v in routes.items()) and not lost(inventory, seen),
                    ("lost routing or regions", lost(inventory, seen)[:4]))
            return current[0]["row_uuid"]

        previous = check("ready", range(4), 2)
        for action, indices, order, count in (("add", [2, 1], range(4), 4), ("remove", [2, 4], [0, 2, 1, 3], 2)):
            if action == "remove" and len(it.read_tracks()) == 1:
                disclose(it, 0, "Room")
                require(len(it.settle("tracks", lambda x: len(x) == 5)) == 5, "cannot see members")
            stopped(it)
            result, refused = it.call("tracks.stack", dict(action=action, stack_index=0, indices=indices,
                                                          confirmed=True, save=True))
            require(not document(it), "unsaved membership")
            uid = check(action, order, count)
            require(uid != previous and not refused and result.get("header_replaced") is True, "header not replaced")
            previous = uid


def only_folder_records(before, after, word="Sub"):
    """A retained empty folder has a channel, object and possibly its automation sequence. The channel is saved as
    "Sub 1" in every language, the object with the localized `word`."""
    extra = lost(after, before)
    channels = [k for k in extra if k[0] == b"OCuA"]
    if len(channels) != 1:
        return False
    channel = channels[0]
    uid = channel[-1][:16]
    objects = [k for k in after if isinstance(k[0], int) and isinstance(k[1], tuple) and k[1][0] == uid]
    if len(objects) != 1:
        return False
    owner, obj = objects[0]
    kind, _, number = channel[1].decode().strip().rpartition(" ")
    if kind != "Sub" or obj[1] != f"{word} {number}":
        return False
    extra.remove(channel)
    extra.remove(("row", obj))
    if not extra:
        return True
    if len(extra) != 1 or extra[0][0] != b"qSvE":
        return False
    event, sequence = extra[0][1:]
    return (int.from_bytes(event[16:20], "little") == owner and sequence is not None
            and sequence[18:19] == b"*")


def anchor_move(it, size):
    from measure_969_moves import observe
    from probe_970 import data, edit, project, saved_rows, stopped
    from probe_1688 import fixture_edits
    source = it.seed if size == 4 else edit(it, it.seed, "Thirty", fixture_edits(saved_rows(data(it.seed)), size))
    with project(it, source, f"Move-{size}"):
        select_mode(it, "mixerPresentationTracks")
        rows, names, routes, inventory, _ = observe(it, "before-move")
        require(len(rows) == len(names) == size, names)
        stopped(it)
        reply, refused = it.call("tracks.stack", dict(action="move", indices=[size-1], after_index=1, confirmed=True))
        after, live, current, seen, strips = observe(it, "after-move")
        order = [0, 1, size-1] + list(range(2, size-1))
        require(after == [rows[i] for i in order] and live == [names[i] for i in order], "move order")
        require(all(current.get(k) == v for k, v in routes.items()) and not lost(inventory, seen),
                ("routes or inventory lost", lost(inventory, seen)[:4]))
        require(not refused and reply.get("passes") and "leftover_strips" in reply, "missing pass receipt")
        require(not lost(seen, inventory) or only_folder_records(inventory, seen, table(it.locale())["Sub"]), "new region or send")


def run(args, passed, errors):
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, False)
    it.copy = out / "Order969.logicx"
    opened = False
    try:
        count = subprocess.run(["osascript", "-e", 'if application "Logic Pro" is running then tell '
                                'application "Logic Pro" to get count of documents'],
                               check=True, capture_output=True, text=True, timeout=15)
        require(count.stdout.strip() in ("", "0"), "another project is open")
        shutil.copytree(FIXTURE, it.copy)
        opened = True
        it.pinned_document = str(it.copy)
        phases = [
            ("twins", ["twins"]),
            ("named", ["named"]),
            ("membership", ["membership"]),
            ("legend", ["hidden-track-legend"]),
            ("folder", ["L3-exact-folder-members", "folder-round-trip", "observed-routes-and-regions"]),
            ("summing", ["L3-one-summing-return"]),
            ("move", ["L2-anchor-move"]),
        ]
        for phase, points in phases:
            if args.only and phase not in args.only:
                continue
            if phase in ("twins", "move", "named", "membership"):
                from measure_969_moves import twins
                it.work = out
                it.seed = FIXTURE
                if not it.server:
                    it.start()
                original_copy = it.copy
                try:
                    if phase != "move":
                        {"twins": twins, "named": named, "membership": membership}[phase](it)
                    else:
                        for size in (4, 30):
                            anchor_move(it, size)
                    passed.add(points[0])
                except TimeoutError:
                    raise
                except Exception as error:
                    errors[points[0]] = str(error)
                finally:
                    it.copy = original_copy
                    it.pinned_document = str(it.copy)
                continue
            it.held = None
            subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=30)
            it.bring(it.L.LOGIC_BUNDLE)
            it.ready()
            owned(it)
            it.note(phase=phase, locale=it.locale())
            try:
                if phase == "legend":
                    observe_legend(it, passed)
                else:
                    if not it.server:
                        it.start()
                    mixer_phase(it, phase, passed, errors)
            except TimeoutError:
                raise
            except Exception as error:
                detail = failure(it, error)
                for point in points:
                    if point not in passed:
                        errors[point] = (errors[point] + "; " if point in errors else "") + detail
            owned(it)
            it.close_own()
    except Exception as error:
        raise RuntimeError(failure(it, error)) from error
    finally:
        signal.alarm(75)
        try:
            if it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.kill()
                    it.server.wait(5)
        finally:
            try:
                if opened and it.read_document_count():
                    owned(it)
                    it.close_own()
                if opened and it.copy.exists():
                    shutil.rmtree(it.copy)
                passed.add("cleanup")
            except Exception as error:
                errors["cleanup"] = failure(it, error)
            finally:
                it.record.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--only", nargs="+", choices=("twins", "named", "membership", "legend", "folder", "summing", "move"))
    args = parser.parse_args()
    points = ("twins", "named", "membership", "hidden-track-legend", "L3-exact-folder-members", "L2-anchor-move", "folder-round-trip",
              "observed-routes-and-regions", "L3-one-summing-return", "cleanup")
    passed, errors = set(), {}

    def stop(*_):
        raise TimeoutError("probe interrupted or timed out")

    for sig in (signal.SIGALRM, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    signal.alarm(510)
    reason = "not measured"
    try:
        run(args, passed, errors)
    except Exception as error:
        if args.only:
            errors["run"] = str(error)
            points += ("run",)
        if len(passed) == len(points):
            passed.discard("cleanup")
        reason = " ".join(f"{type(error).__name__} {error}".split())
    finally:
        signal.alarm(0)
    if args.only:
        points = [p for p in points if p in passed or p in errors]
    for point in points:
        reason_seen = errors.get(point, reason)
        reason_seen = " ".join(reason_seen.splitlines())
        print(f"PASS {point}" if point in passed else f"FAIL {point} {reason_seen}")
    print(f"RESULT {len(passed)}/{len(points)}")
    return int(len(passed) != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
