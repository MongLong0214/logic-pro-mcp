#!/usr/bin/env python3
"""Run once per locale with Logic stopped and no documents. Use a private copy
of the cached 32-track session. Use two uniquely named audio tracks,
the designated source and peer. Reserve buses 5 and 6.
The interface must expose Output 3-4.
"""
import argparse
import re
import shutil
import signal
import subprocess
import time
import traceback
import uuid
from pathlib import Path

from session_fixture import rail_access
from recipe_runner import Live, checked_send_mode

STEREO = dict(kind="stereo_output")
PAIR = dict(kind="physical", ports=[3, 4])
EMPTY = dict(kind="no_send")
BUS = dict(kind="bus", number=5)
OTHER = dict(kind="bus", number=6)
POINTS = ("population32", "input-change", "input-restore", "receiver-graph",
          "bus-output", "bus-graph", "foreign-edit", "bus-restore", "send-add",
          "send-add-inverse", "send-recreate", "send-change", "send-graph", "send-restore", "send-remove",
          "sidechain-change", "sidechain-restore", "cancel", "physical-output",
          "physical-restore", "unreadable-after", "cleanup")
HEAD = POINTS[:POINTS.index("bus-output")] + ("cleanup",)
TAIL = POINTS[POINTS.index("send-remove"):]

# What a slot is called before Logic has drawn its strip (LB-204).
GENERIC_SLOTS = ("audioPluginSlotLabel", "unassignedInputSlotLabel", "outputPopupOutputSubmenuTitle", "sendButtonPlaceholder")


class RoutingLive(Live):
    def record_reply(self, op, params, front, start, result):
        reply, refused = super().record_reply(op, params, front, start, result)
        if op == "mixer.ensure_aux_bus_verified" and reply.get("error") == "routing_dependency_unknown":
            # The fixture closes its project as it unwinds. Read before returning to it.
            try:
                self.note(aux_route_ax=self.aux_route_ax(reply.get("strips", [])))
            except TimeoutError:
                raise
            except Exception as error:
                self.note(aux_route_read_error=location(error))
        return reply, refused

    def aux_route_ax(self, unread):
        window = self.window()
        area, = self.project_mixers(window)
        names = {item.get("name") for item in unread}
        rows = []
        for index, (name, row) in enumerate(self.named_strips(area)):
            if name not in names:
                continue
            children = self.ax.children(row)
            controls = [{key: self.get(child, key) for key in
                         ("AXRole", "AXDescription", "AXHelp", "AXValue", "AXValueDescription", "AXEnabled")}
                        for child in children]
            rows.append(dict(index=index, name=name, frame=self.ax.frame(row), controls=controls))
        parent = self.get(area, "AXParent")
        return dict(window=self.get(window, "AXTitle"), viewport=self.ax.frame(parent) if parent is not None else None,
                    rows=rows)


def location(error):
    frame = traceback.extract_tb(error.__traceback__)[-1]
    return f"{Path(frame.filename).name}:{frame.lineno} {error!r}"


def require(condition, seen):
    if not condition:
        raise RuntimeError(str(seen))


def graph_layout(it):
    area = it.mixer_area()
    selected = it.get(area, "AXSelectedChildren")
    rows = [(name, it.ax.frame(row), row in selected) for name, row in it.named_strips(area)] if selected is not None else []
    require(rows and all(frame for _, frame, _ in rows)
            and sum(mark for _, _, mark in rows) == len(selected), "unread Mixer layout")
    return rows


def layout_kept(before, after, effects):
    """Logic scrolls a selected strip into view. Accept that sideways move only when the reply gives exactly it."""
    if before == after:
        return effects.get("restoration") == "restored" and "mixer_origin_after" not in effects
    (_, old, _), (_, new, _) = before[0], after[0]
    shift = new[0] - old[0]
    return (shift != 0 and effects.get("restoration") == "partially_restored" and not effects.get("reason")
            and "mixer_horizontal_viewport" in (effects.get("changed") or [])
            and effects.get("mixer_origin_before") == list(old[:2])
            and effects.get("mixer_origin_after") == list(new[:2])
            and [(name, (x + shift, y, w, h), mark) for name, (x, y, w, h), mark in before]
            == [(name, tuple(frame), mark) for name, frame, mark in after])


def settled(read, limit=6, pause=0.6):
    """The first reading that two reads, a pause apart, agree on. One read of a large Mixer can take longer than the
    whole limit, so four are always taken."""
    start, last, reads = time.monotonic(), read(), 1
    while reads < 4 or time.monotonic() - start < limit:
        time.sleep(pause)
        now, reads = read(), reads + 1
        if now == last:
            return now
        moved = [pair for pair in zip(last, now) if pair[0] != pair[1]][:3] if isinstance(now, list) else (last, now)
        last = now
    raise RuntimeError(f"the Mixer did not come to rest: {reads} reads in {time.monotonic() - start:.1f} s, last change {moved}")


def population_changes(before, after, undrawn, hidden=()):
    """Strips that differ. A strip outside the view (hidden) shows no slots until Logic draws it (LB-204, 13.0.1):
    there an empty, missing or generic field may become known. A known one may not change, and none in view.
    `undrawn` tells the generic captions of the slots. An undrawn slot of any kind can be read as an insert, and its
    bypass cannot be trusted, so in a hidden strip such a row may take any value or go."""
    def unknown(value):
        generic = isinstance(value, dict) and list(value) == ["text"] and not re.search(r"\d", value["text"])
        return value in (None, [], {}) or generic

    def kept(old, new):
        return len(old) == len(new) and all(a == b or (undrawn(a[0]) and a[1] == b[1]) for a, b in zip(old, new))

    def drawn(old, new):
        rest = iter(new)
        return len(new) <= len(old) and all(row in rest for row in old if not undrawn(row[0]))

    def same(i, a, b):
        return all(a.get(key) == b.get(key) or (i in hidden and unknown(a.get(key)))
                   or (key == "inserts" and (drawn if i in hidden else kept)(a[key], b[key])) for key in {*a, *b})

    if len(before) != len(after):
        return [f"{len(before)} -> {len(after)} strips"]
    return [[i, a, b] for i, (a, b) in enumerate(zip(before, after)) if not same(i, a, b)]


def outside_view(it):
    """Strips that are not wholly inside the Mixer's scroll view."""
    area = it.mixer_area()
    left, _, width, _ = it.ax.frame(it.get(area, "AXParent"))
    return {i for i, (_, frame, _) in enumerate(graph_layout(it))
            if frame[0] < left or frame[0] + frame[2] > left + width}


def out_of_view(it, frame):
    left, _, width, _ = it.ax.frame(it.mixer_area())
    return frame[0] < left or frame[0] + frame[2] > left + width


def scroll_mixer(it, end):
    """View > Scroll To of the Mixer itself."""
    pane = it.get(it.mixer_area(), "AXParent")
    titled = lambda e, key: it.L.matches(it.get(e, "AXTitle") or it.get(e, "AXDescription"), key)
    button, = [e for e, _ in it.ax.walk(pane, 4) if it.get(e, "AXRole") == "AXMenuButton" and titled(e, "viewMenuBar")]
    hosts = [button]
    while hosts[-1] != pane:
        hosts.append(it.get(hosts[-1], "AXParent"))

    def menus():
        found = []
        for e in [e for host in hosts for e in it.ax.children(host)]:
            if it.get(e, "AXRole") == "AXMenu" and e not in found:
                found.append(e)
        return found

    owned(it)
    require(not menus() and not it.popup_windows(), "pre-existing menu")
    it.ax.perform(button, "AXPress")
    menu, = wait_for(menus)
    try:
        scroll, = [e for e in it.ax.children(menu) if titled(e, "mixerScrollToMenuItem")]
        sub, = it.ax.children(scroll)
        leaf, = [e for e in it.ax.children(sub) if titled(e, end)]
        it.ax.perform(leaf, "AXPress")
    finally:
        if menu in menus():
            it.ax.perform(menu, "AXCancel")
        wait_for(lambda: not menus() and not it.popup_windows())


def drawn_strips(it):
    """Every strip, after Logic has drawn the hidden ones that show no route yet (LB-204). Ends with the source in view."""
    def unread():
        generic = lambda text: it.L.matches(text, "outputPopupOutputSubmenuTitle")
        frames = [frame for _, frame, _ in graph_layout(it)]
        return [i for i, (row, frame) in enumerate(zip(it.strips(), frames)) if out_of_view(it, frame)
                and (generic((row["output"] or {}).get("text", "")) or row.get("automation") is None)]

    before, views = settled(unread), {}
    if before:
        # The Master stands behind the last output, outside the view that starts at the outputs (LB-235).
        for end in ("mixerScrollToOutputsMenuItem", "mixerTypeFilterMasterVCA", "mixerTypeFilterAudio"):
            scroll_mixer(it, end)
            settled(lambda: graph_layout(it))
            # Logic draws a strip a moment after it came into view (the Master after a new output, 12-29).
            views[end] = [row["name"] for row in settled(it.strips) if row.get("automation") is None]
        if out_of_view(it, it.ax.frame(strip(it, 0))):
            scroll_mixer(it, "mixerScrollToOutputsMenuItem")
            settled(lambda: graph_layout(it))
        it.note(drawn=before, still_undrawn=unread(), no_mode=views)
    return settled(it.strips)


def inspect_graph(it, point):
    owned(it)
    selected, before = it.read_tracks_selected(), graph_layout(it)
    it.note(point=point, selected_before=selected, layout_before=before)
    body, refused = it.call("project.inspect_session", dict(allow_ui_navigation=True,
        domains=["tracks", "strips", "associations", "routing"]))
    effects = body.get("ui_effects") or {}
    if refused or not isinstance((body.get("strips") or {}).get("rows"), list):
        raise RuntimeError(f"{point} inspect_session: {body.get('error')} {body.get('hint')} "
                           f"effects={effects} selected_before={selected} fields={sorted(body)}")
    owned(it)
    current, after = it.read_tracks_selected(), graph_layout(it)
    if selected != current or not layout_kept(before, after, effects):
        it.note(point=point, selected_after=current, layout_after=after, effects=effects)
        raise RuntimeError(f"{point} inspection restoration: {selected} -> {current}, "
                           f"layout_changed={before != after}, effects={effects}")
    if before != after:
        it.note(point=point, layout_after=after, effects=effects)
    return body


def matches_receivers(rows, expected, receivers, observed):
    refs = [graph_reference(rows, name) for name in expected]
    return len(set(refs)) == len(expected) and sorted(receivers) == sorted(expected) and sorted(observed) == sorted(refs)


def graph_reference(rows, name):
    matches = [(i, row) for i, row in enumerate(rows) if row.get("name") == name]
    ref = matches[0][1].get("mixer_strip_ref") if len(matches) == 1 else None
    require(isinstance(ref, str) and ref, [name, [(i, row.get("reason")) for i, row in matches]])
    return ref


def wait_for(read, limit=4):
    end = time.monotonic() + limit
    while time.monotonic() < end:
        value = read()
        if value:
            return value
        time.sleep(.08)
    caller = traceback.extract_stack(limit=2)[0]
    raise RuntimeError(f"AX observation timed out at {Path(caller.filename).name}:{caller.lineno} {caller.line}")


def strip(it, i):
    row, = [e for name, e in it.named_strips(it.mixer_area()) if name == it.names[f"track{i}"]]
    return row


def owned(it):
    require(it.read_document_count() == 1 and it.get(it.app(), "AXMainWindow") == it.window()
            and it.front() == it.L.LOGIC_BUNDLE, "lost fixture ownership")
    for key in ("play", "record"):
        require(it.get(it.pane(key), "AXValue") == 0, f"{key} not stopped")


def side_source(it):
    """Open the insert independently and read only menu marks, never the stale pop-up title."""
    windows = lambda: list(it.get(it.app(), "AXWindows") or [])
    before = windows()
    button, = [b for g in it.ax.children(strip(it, 0)) if it.get(g, "AXDescription") == "Compressor"
               for b in it.ax.children(g) if it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]
    it.ax.perform(button, "AXPress")
    window, = wait_for(lambda: [w for w in windows() if w not in before])
    menu = None
    try:
        require(not it.get(window, "AXDocument") and not it.get(window, "AXModal"), "unexpected window")
        selector, = wait_for(lambda: [e for e in it.ax.children(window) if it.get(e, "AXRole") == "AXPopUpButton"
                                      and (it.get(e, "AXHelp") or "").startswith(("Side Chain", "사이드 체인"))])
        it.ax.perform(selector, "AXPress")
        menu, = wait_for(lambda: [e for e in it.ax.children(selector) if it.get(e, "AXRole") == "AXMenu"]
                         or [e for e in it.ax.children(window) if it.get(e, "AXRole") == "AXMenu"])
        marks = [(depth, it.get(e, "AXTitle")) for e, depth in it.ax.walk(menu, 8)
                 if it.get(e, "AXRole") == "AXMenuItem" and it.get(e, "AXMenuItemMarkChar") == "✓"]
        it.note(side_marks=marks)
        if len(marks) == 1 and marks[0][0] == 1 and marks[0][1] in ("Internal", "None", "내부", "내장"):
            return "none"
        title, = [title for depth, title in marks if depth > 1]
        require(all(t == title for _, t in marks), marks)
        return title
    finally:
        if menu is not None:
            it.ax.perform(menu, "AXCancel")
        if window in windows() and not it.get(window, "AXDocument") and not it.get(window, "AXModal"):
            it.ax.perform(it.get(window, "AXCloseButton"), "AXPress")
            wait_for(lambda: window not in windows())


def send_settings(it, destination=BUS, *, occurrence=None):
    """A knob or an Aux alone cannot prove a Send destination."""
    row = strip(it, 0)
    groups = [g for g in it.ax.children(row) if it.get(g, "AXRole") == "AXGroup"
              and it.route(it.get(g, "AXDescription") or "") == destination]
    if occurrence is None:
        group, = groups
    else:
        require(len(groups) == 2, "expected two equal Sends")
        group = groups[occurrence]
    children = it.ax.children(group)
    bypass, = [e for e in children if it.get(e, "AXRole") == "AXCheckBox"
               and it.L.matches(it.get(e, "AXDescription"), "pluginBypassControl")]
    require(it.get(bypass, "AXValue") == 0, "Send bypass unreadable or on")
    button, = [e for e in children if it.get(e, "AXRole") == "AXButton"]
    area = it.get(row, "AXParent")
    menus = lambda: [m for m in it.ax.children(area) if it.get(m, "AXRole") == "AXMenu"]
    require(not menus() and not it.popup_windows(), "pre-existing menu")
    it.ax.perform(button, "AXPress")
    menu, = wait_for(menus)
    try:
        marked = [(depth, it.get(e, "AXTitle")) for e, depth in it.ax.walk(menu, 8)
                  if it.get(e, "AXRole") == "AXMenuItem" and it.get(e, "AXMenuItemMarkChar") == "✓"]
        it.note(send_marks=marked)
        mode = checked_send_mode([t for d, t in marked if d == 1])["mode"]
        leaf, = [t for d, t in marked if d > 1]
        return mode, it.route(leaf.partition("→")[0].strip())
    finally:
        it.ax.perform(menu, "AXCancel")
        wait_for(lambda: not menus() and not it.popup_windows())


def normalized_output(route):
    if route and re.fullmatch(r"(?:Output|출력|Out)\s*3\s*[-–]\s*4", route.get("text", ""), re.I):
        return PAIR
    return route


def output(it):
    return normalized_output(it.read_strip(0, "output"))


def output_observer(it):
    # Read the captured output button in the cancellation race, avoiding a walk
    # of every strip between the forward change and the cancellation request.
    row = strip(it, 0)
    children = it.ax.children(row)
    button, = [e for e, kind in zip(children, it.slot_kinds(children))
               if kind == "output" and it.get(e, "AXRole") == "AXButton"]

    def read():
        label = it.get(button, "AXDescription")
        if label and it.get(button, "AXParent") == row and row in it.ax.children(it.mixer_area()):
            return normalized_output(it.route(label))
        # Logic can retire the control when the route lands.
        return normalized_output(it.strip(strip(it, 0))["output"])
    require(read() == STEREO, "initial output was not Stereo")
    return read


def compensated(key, pending, refused, terminal, observed, baseline):
    comp = terminal.get("compensation") or {}
    journal = comp.get("journal_summary") or {}
    return (not refused and pending.get("status") == "cancellation_requested"
            and pending.get("idempotency_key") == terminal.get("idempotency_key") == key
            and terminal.get("saga_state") == "fullyCompensated" and comp.get("fully_compensated") is True
            and journal.get("forward_write_boundary_count") == journal.get("verified_compensation_count") == 1
            and journal.get("compensation_write_boundary_count") == 1 and observed == baseline)


def designated(info, tracks):
    saved = [row["name"] for row in info["rows"]]
    hidden = info["hidden"]
    require(info["tracks"] == len(saved) == 32 and len(set(hidden)) == len(hidden) == 2
            and all(saved.count(name) == 1 for name in hidden)
            and [name for name in saved if name not in hidden] == info["visible"] == tracks, [saved, tracks])
    require(info["source"] != info["peer"], info["source"])
    indices = []
    for name in (info["source"], info["peer"]):
        require(saved.count(name) == tracks.count(name) == 1, name)
        indices.append(tracks.index(name))
    return indices


def reveal_headers(it, saved, show=True):
    def switches():
        return [it.get(e, "AXValue") for e, _ in it.ax.walk(it.window(), 12)
                if it.get(e, "AXRole") == "AXCheckBox"
                and it.L.matches((it.get(e, "AXDescription") or "").split("   ")[0], "trackHiddenViewControl")]

    owned(it)
    require(switches() == [int(not show)], "unexpected hidden view switch")
    bar = it.get(it.app(), "AXMenuBar")
    track, = [e for e in it.ax.children(bar) if it.L.matches(it.get(e, "AXTitle"), "trackMenuBar")]
    leaf, = [e for menu in it.ax.children(track) for e in it.ax.children(menu)
             if it.get(e, "AXRole") == "AXMenuItem" and it.L.matches(it.get(e, "AXTitle"), "toggleHideViewMenuItem")]
    require(it.get(it.app(), "AXFocusedWindow") == it.window() and it.get(leaf, "AXEnabled") == 1,
            "Toggle Hide View unavailable")
    status = it.ax.perform(leaf, "AXPress")
    end = time.monotonic() + 5
    while True:
        tracks = it.read_tracks()
        if tracks == saved or time.monotonic() >= end:
            values = switches()
            it.note(hidden_view=dict(press_status=status, switches=values, headers=tracks))
            if tracks == saved and values == [int(show)]:
                return tracks
            if time.monotonic() >= end:
                raise RuntimeError(f"Toggle Hide View AXPress={status}, switches={values}, headers={tracks}")
        time.sleep(.12)


def prepare_peer_input(it, peer):
    from session_fixture import select_track
    # The mixed fixture shares a strip and the designated receiver is not track zero.
    owned(it)
    require(select_track(it, it.names["track1"]) == peer, "peer header moved")
    area, = it.project_mixers(it.window())
    row, fields, _ = it.target_strip(1, area)
    children = it.ax.children(row)
    button, = [e for e, kind in zip(children, it.slot_kinds(children))
               if kind == "input" and it.get(e, "AXRole") == "AXButton"]

    frame = it.ax.frame(button)
    window = it.window()

    def held():
        return (it.front() == it.L.LOGIC_BUNDLE and it.window() == window and it.get(it.app(), "AXMainWindow") == window
                and list(it.project_mixers(window)) == [area] and it.read_tracks_selected() == [peer]
                and frame and it.ax.frame(button) == frame
                and list(it.get(area, "AXSelectedChildren") or []) == [row]
                and it.get(row, "AXParent") == area and it.get(button, "AXParent") == row
                and button in it.ax.children(row))

    def menus():
        return [e for e in it.ax.children(area) if it.get(e, "AXRole") == "AXMenu"]

    require(fields["input"] and fields["input"] not in (BUS, OTHER) and held() and not menus() and not it.overlays(),
            "peer input setup lost custody")
    status = it.ax.perform(button, "AXPress")
    it.note(peer_input_open=dict(index=peer, status=status, frame=it.ax.frame(button)))
    menu, = wait_for(menus)

    def attached():
        rect = it.ax.frame(menu)
        if not rect or menus() != [menu] or it.get(menu, "AXParent") != area or not held():
            return False
        x, y, w, h = frame
        left, top, width, height = rect
        return (min(w, h, width, height) > 0 and left <= x + w and x <= left + width
                and top <= y + h and y <= top + height)

    try:
        require(attached(), "input popup not attached to peer")
        parent, = [e for e in it.ax.children(menu)
                   if it.L.matches(it.get(e, "AXTitle"), "outputPopupBusSubmenuTitle")]
        item, = [e for e, _ in it.ax.walk(parent, 4) if it.get(e, "AXRole") == "AXMenuItem"
                 and it.input_bus_leaf(it.get(e, "AXTitle") or "", BUS["number"])]
        require(it.get(item, "AXEnabled") == 1 and attached(), "peer input menu changed")
        it.ax.perform(item, "AXPress")
    finally:
        if menus() == [menu] and attached():
            it.ax.perform(menu, "AXCancel")
        wait_for(lambda: not menus() and not it.popup_windows())
    wait_for(lambda: it.read_strip(1, "input") == BUS)


def send_census(it):
    row = strip(it, 0)
    children = it.ax.children(row)
    census = []
    kinds = it.slot_kinds(children)
    require(len(kinds) == len(children), "incomplete slot classification")
    for child, kind in zip(children, kinds):
        role = it.get(child, "AXRole")
        require(role, "unread strip child")
        if role == "AXButton" and kind == "send":
            census.append(False)
        elif role == "AXGroup":
            controls = it.ax.children(child)
            bypass = [e for e in controls if it.get(e, "AXRole") == "AXCheckBox"
                      and it.L.matches(it.get(e, "AXDescription"), "pluginBypassControl")]
            if any(it.L.matches(it.get(e, "AXDescription"), "automationModeContext") for e in controls):
                continue
            if not any(it.L.matches(it.get(e, "AXDescription"), "pluginSlotOpenControl") for e in controls):
                require(len(bypass) == 1 and it.get(bypass[0], "AXValue") in (0, 1), "unread Send group")
                census.append(True)
    require(census and kinds.count("sendLevel") == sum(census), [census, kinds])
    return census


def empty_sends(it):
    require(not any(send_census(it)), "occupied Send remains")
    return it.read_strip(0, "sends")


def send_ordinal(it, slots, creating=False):
    census = send_census(it)
    require(len(slots) == len(census), [census, slots])
    for i, (occupied, slot) in enumerate(zip(census, slots)):
        require(slot["ordinal"] == i and (slot["state"].startswith("occupied") if occupied
                else slot["state"] == "observed_empty"), [census, slots])
    if creating:
        require(not any(census), census)
        return len(census) - 1
    ordinal, = [i for i, used in enumerate(census) if used]
    return ordinal


def exercise(it, results, info):
    from session_fixture import select_track
    from probe_slot_kinds import select_mode

    def reference(index):
        # Live.reference checks the real Arrange index. Measurement helpers
        # use the two designated names even when neither is at index zero.
        key = f"track{index}"
        previous = it.names.get(key)
        it.names[key] = tracks[index]
        try:
            return it.reference(index)
        finally:
            it.names[key] = previous

    def check(point, ok, seen):
        results[point] = None if ok else str(seen)
        it.note(point=point, observed=seen)
        require(ok, seen)

    def write(point, op, params, read, expected):
        owned(it)
        body, refused = it.call("mixer." + op, params)
        time.sleep(.4)
        owned(it)
        seen = read()
        check(point, seen == expected and not refused and body.get("state") == "A",
              [seen, body.get("state"), body.get("error"), body.get("reason"), body.get("hint")])

        return body.get("inverse")

    def replay(point, inverse, command, index, read, expected, *, stale=False):
        require(inverse and inverse["tool"] == "logic_mixer" and inverse["command"] == command, inverse)
        params = dict(inverse["params"])
        require(params.get("inverse_id"), params)
        if index is not None:
            require(inverse.get("requires_fresh_target_ref") is True, inverse)
            params["target_ref"] = reference(index)
            if command == "set_send_output_verified":
                require(params["ordinal"] == send_ordinal(it, it.send_slots), params)
        if stale:
            owned(it)
            body, _ = it.call("mixer." + command, params)
            seen = read()
            check(point, body.get("error") == "stale_snapshot" and body.get("write_attempted") is False
                  and seen == expected, [seen, body.get("error")])
            return
        return write(point, command, params, read, expected)

    def graph(point):
        # The menu of a plain main output is read for the selected strip; the others are counted as unchecked.
        select_track(it, info["source"])
        body = inspect_graph(it, point)
        routing = body.get("routing") or {}
        rows = (body.get("strips") or {}).get("rows", [])
        edges = routing.get("edges", [])

        source = graph_reference(rows, it.names["track0"])
        receivers = [r["name"] for r in it.strips() if r["input"] == BUS]
        observed = [e["destination"] for e in edges if e["kind"] == "inputAssignment"
                    and e["source"] == "bus_5" and e["provenance"] == "axInputMenuCheckmark"]
        expected = [info["peer"], info["hidden"][0]]
        ok = matches_receivers(rows, expected, receivers, observed)
        main = [e["destination"] for e in edges if e["source"] == source and e["kind"] == "mainOutput"]
        sends = [e for e in edges if e["source"] == source and e["kind"] == "send"]
        facts = (routing.get("observations") or {}).get(source, {})
        modes = [it.get(e, "AXValue") for e in it.ax.children(strip(it, 0))
                 if (it.get(e, "AXDescription") or "").lower() in ("channel mode", "채널 모드")]
        ok = ok and len(modes) == 1 and bool(modes[0]) and modes == [facts.get("ax_channel_mode")]
        destination = BUS if point == "bus-graph" else STEREO
        ok = ok and output(it) == destination and main == ["bus_5" if destination == BUS else "output_stereo"]
        if point == "send-graph":
            slots = facts.get("send_slots", [])
            ordinal = send_ordinal(it, slots)
            slot = slots[ordinal]
            mode, marked_bus = send_settings(it)
            level = it.read_send0_level()
            ok = (ok and it.read_strip(0, "sends") == [[BUS, False]] and len(sends) == 1
                  and sends[0]["destination"] == "bus_5" and sends[0].get("observedSendOrdinal") == ordinal
                  and marked_bus == BUS and mode and slot.get("mode") == mode and slot.get("bypassed") is False
                  and level and level == slot.get("level_description"))
        else:
            ok = ok and not sends and not it.read_strip(0, "sends")
        check(point, ok, [receivers, observed, main, modes, sends, facts])

    def route(point, old, new):
        require(output(it) == old, output(it))
        return write(point, "set_output_verified", dict(target_ref=reference(source),
                     expected_current=old, destination=new), lambda: output(it), new)

    def send(point, old, new):
        seen = it.read_strip(0, "sends")
        require(seen == ([] if old == EMPTY else [[old, False]]), seen)
        ref = reference(source)
        ordinal = send_ordinal(it, it.send_slots, old == EMPTY)
        return write(point, "set_send_output_verified", dict(target_ref=ref, ordinal=ordinal,
                     replace_existing=old != EMPTY, expected_current=old, destination=new),
                     lambda: it.read_strip(0, "sends"), [[new, False]])

    tracks = it.read_tracks()
    visible_source, _ = designated(info, tracks)
    visible = len(tracks)
    saved = [row["name"] for row in info["rows"]]
    # The saved selection can be the second header of a shared strip. A Mixer
    # selection of that strip returns to its first header. Keep both in scope.
    it.note(saved_selection=it.read_tracks_selected())
    require(select_track(it, info["source"]) == visible_source and it.read_tracks() == tracks,
            "hidden rail changed during source selection")
    if not it.tail:
        # Selecting a track redraws its strip; for a moment it shows no slots.
        original, hidden = settled(it.strips), outside_view(it)
        report = inspect_graph(it, "population32")
        rows = report["strips"]["rows"]
        after = settled(it.strips)
        changes = population_changes(original, after, lambda text: any(it.L.matches(text, key) for key in GENERIC_SLOTS), hidden)
        it.note(population_changes=changes, hidden=sorted(hidden), highlighted=[mark for _, _, mark in graph_layout(it)].index(True))
        require(it.read_tracks() == tracks and not changes
                and sorted(r["name"] for r in rows) == sorted(r["name"] for r in original),
                f"hidden Mixer population changed: {changes}")
        for name in info["hidden"]:
            graph_reference(rows, name)
        shared = saved[info["shared_indices"][0]]
        aliases = [r["mixer_strip_ref"] for r in report["associations"]["rows"]
                   if tracks[r["track_index"]] == shared]
        # Pairing tracks with strips is #965 and #2012. Here a pair that is reported must be right, and one left out admitted.
        require(set(aliases) <= {graph_reference(rows, shared)}
                and (len(aliases) == 2 or report["associations"]["coverage"] == "partial"), [shared, aliases])
        for name, number in info["returns"].items():
            # Before the inspection these strips can be undrawn and show nothing, so read them after it.
            shown = [r["input"] for r in after if r["name"] == name]
            require(shown == [dict(kind="bus", number=number)], [name, "strip", shown])
            edges = [e for e in report["routing"]["edges"] if e["kind"] == "inputAssignment"]
            require(graph_reference(rows, name) in [e["destination"] for e in edges if e["source"] == f"bus_{number}"],
                    [name, "edges", [e["source"] for e in edges], [r.get("input") for r in rows if r.get("name") == name]])
    tracks = reveal_headers(it, saved)
    if not it.tail:
        check("population32", tracks == saved, [visible, tracks])
    source, peer = (tracks.index(info[key]) for key in ("source", "peer"))
    it.names.update(track0=info["source"], track1=info["peer"])
    select_mode(it, "mixerPresentationAll")
    lists = it.pane("listEditors")
    if lists is not None and it.get(lists, "AXValue") == 1:
        it.ax.perform(lists, "AXPress")
        wait_for(lambda: it.get(lists, "AXValue") == 0)
    owned(it)
    require(output(it) == STEREO and it.read_strip(0, "sends") == [], it.strip(strip(it, 0)))
    require(all(s["input"] not in (BUS, OTHER) for s in it.strips()), "reserved bus already occupied")
    it.names["track1"] = info["hidden"][0]
    prepare_peer_input(it, tracks.index(it.names["track1"]))
    it.names["track1"] = info["peer"]
    prepare_peer_input(it, peer)
    if not it.tail:
        inverse = write("input-change", "set_input_bus_verified", dict(target_ref=reference(peer),
                        replace_existing=True, expected_current=BUS, destination=OTHER),
                        lambda: it.read_strip(1, "input"), OTHER)
        replay("input-restore", inverse, "set_input_bus_verified", peer, lambda: it.read_strip(1, "input"), BUS)
        reveal_headers(it, info["visible"], show=False)
        graph("receiver-graph")
        if it.head:
            return
        reveal_headers(it, saved)
        inverse = route("bus-output", STEREO, BUS)
        graph("bus-graph")
        replay("bus-restore", inverse, "set_output_verified", source, lambda: output(it), STEREO)

        def setup_output(old, new):
            ref = reference(source)
            owned(it)
            result, refused = it.call("mixer.set_output_verified", dict(target_ref=ref, expected_current=old, destination=new))
            require(not refused and result.get("state") == "A" and output(it) == new, [result.get("error"), result.get("hint"), output(it)])
            return result.get("inverse")

        third = dict(kind="bus", number=info["buses"][0])
        require(third not in (BUS, STEREO), third)
        stale = setup_output(STEREO, BUS)
        setup_output(BUS, third)
        replay("foreign-edit", stale, "set_output_verified", source, lambda: output(it), third, stale=True)
        setup_output(third, STEREO)

        created = send("send-add", EMPTY, STEREO)
        replay("send-add-inverse", created, "set_send_output_verified", source, lambda: empty_sends(it), [])
        # Changing a destination can retire a created control. Exercise the creation
        # inverse before separately exercising destination replacement.
        send("send-recreate", EMPTY, STEREO)
        changed = send("send-change", STEREO, BUS)
        graph("send-graph")
        replay("send-restore", changed, "set_send_output_verified", source,
               lambda: it.read_strip(0, "sends"), [[STEREO, False]])
        ref = reference(source)
        write("send-remove", "set_send_output_verified", dict(target_ref=ref, ordinal=send_ordinal(it, it.send_slots),
              expected_current=STEREO, replace_existing=True, destination=EMPTY), lambda: empty_sends(it), [])

    results["send-remove"] = "removal compensation pending"
    inserts = it.read_strip(0, "inserts")
    require(all(row[0] != "Compressor" for row in inserts), inserts)
    plugin = dict(track=source, slot=len(inserts), plugin_name="Compressor")
    owned(it)
    body, failed = it.call("mixer.insert_plugin", dict(plugin, confirmed=True))
    require(not failed and body.get("state") == "A", body.get("error"))
    require(it.read_strip(0, "inserts") == inserts + [["Compressor", False]] and side_source(it) == "none", inserts)
    target = dict(kind="track", name=tracks[peer])
    inverse = write("sidechain-change", "set_side_chain_verified",
                    dict(plugin, source=target, expected_current=dict(kind="none")),
                    lambda: side_source(it).startswith(tracks[peer] + " ("), True)
    replay("sidechain-restore", inverse, "set_side_chain_verified", None, lambda: side_source(it), "none")

    def call(op, params):
        owned(it)
        body, failed = it.call(op, params)
        require(not failed, [op, body.get("error")])
        return body

    with rail_access(it, source):
        call("tracks.select", dict(index=source))
    require(it.read_tracks_selected() == [source], it.read_tracks_selected())
    baseline = drawn_strips(it)
    report = call("project.inspect_session", dict(allow_ui_navigation=True, scope="selection",
                  domains=["tracks", "strips", "associations", "routing"]))
    row, = [r for r in report["tracks"]["rows"] if r["is_selected"]]
    require(row["name"] == tracks[source], row)
    policy = dict(schema="logic_pro_mcp_repair_policy.v1", project_ref=report["project"]["project_ref"],
                  targets=[dict(handle="source", track_ref=row["track_ref"])], outputs=[dict(target="source", bus=5)])
    plan = call("project.plan_session_repair", dict(snapshot_id=report["snapshot_id"], policy=policy))
    require(plan["executable"], plan.get("reasons"))
    observe_output = output_observer(it)
    key, pending, refused, terminal = cancel_after(it, plan, lambda: observe_output() == BUS)
    check("cancel", compensated(key["idempotency_key"], pending, refused, terminal, drawn_strips(it), baseline)
          and output(it) == STEREO and not it.popup_windows(),
          [output(it), pending.get("status"), terminal.get("saga_state")])
    inverse = route("physical-output", STEREO, PAIR)
    replay("physical-restore", inverse, "set_output_verified", source, lambda: output(it), STEREO)


def cancel_after(it, plan, observed):
    key = dict(idempotency_key=str(uuid.uuid4()))
    params = dict(key, plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True)
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    def seen():
        try:
            return observed()
        except (ValueError, RuntimeError):   # the strips are being drawn again: for a moment none has the name, or a child of one has no role
            return None
    wait_for(seen, 120)
    pending, refused = it.call("system.saga_cancel", key)
    # Before and after each write the repair reads the whole session: 340 s with 32 tracks (12-29).
    result = it.receive(request, limit=420)["result"]
    terminal, _ = it.record_reply("project.apply_session_repair", params, front, start, result)
    owned(it)
    return key, pending, refused, terminal


def stopped_after_loss(terminal, strips, expected):
    steps = terminal.get("steps", [])
    if len(steps) != 1 or steps[0].get("operation_id") != "mixer.set_output_verified":
        return False
    first = steps[0]
    proof = first.get("evidence", {}).get("verification", {})
    summary = (terminal.get("compensation") or {}).get("journal_summary", {})
    return (terminal.get("state") in ("B", "C") and first.get("result", {}).get("write_boundary_crossed") is True
            and proof.get("disposition") == "unknown" and proof.get("readback", False) is None
            and summary.get("forward_write_boundary_count") == 1 and strips == expected)


def unreadable_after(it, info, results):
    # The existing two-step repair requires exactly one Send and one empty row.
    # Use the shared fixture's pre-parallel copy for this failure injection only.
    from probe_slot_kinds import select_mode
    select_mode(it, "mixerPresentationAll")
    tracks = it.read_tracks()
    require(tracks == info["flat_names"], tracks)
    index, = [i for i, name in enumerate(tracks) if name == info["source"]]
    it.names["track0"] = it.names[f"track{index}"] = info["source"]

    def call(op, params):
        owned(it)
        body, failed = it.call(op, params)
        require(not failed, [op, body.get("error")])
        return body

    with rail_access(it, index):
        call("tracks.select", dict(index=index))
    require(it.read_tracks_selected() == [index] and output(it) == STEREO, it.read_tracks_selected())
    ref = it.reference(index)
    created = call("mixer.set_send_output_verified", dict(target_ref=ref,
                   ordinal=send_ordinal(it, it.send_slots, True), expected_current=EMPTY,
                   destination=STEREO, replace_existing=False))
    require(created.get("state") == "A" and it.read_strip(0, "sends") == [[STEREO, False]], created.get("state"))
    mode, checked = send_settings(it, STEREO)
    require(checked == STEREO and mode, [checked, mode])
    if mode != "post_fader":
        ref = it.reference(index)
        call("mixer.set_send_mode_verified", dict(target_ref=ref, ordinal=send_ordinal(it, it.send_slots),
                                                  mode="post_fader", expected_current=mode))
        require(send_settings(it, STEREO) == ("post_fader", STEREO), "could not establish Send mode")
    baseline = drawn_strips(it)
    def plan_for(outputs):
        report = call("project.inspect_session", dict(allow_ui_navigation=True, scope="selection",
                      domains=["tracks", "strips", "associations", "routing"]))
        row, = [r for r in report["tracks"]["rows"] if r["is_selected"]]
        require(row["name"] == info["source"], row)
        source, = [s for s in report["strips"]["rows"] if s["name"] == info["source"]]
        ordinal = send_ordinal(it, source["send_slots"])
        policy = dict(schema="logic_pro_mcp_repair_policy.v1", project_ref=report["project"]["project_ref"],
                      targets=[dict(handle="source", track_ref=row["track_ref"])],
                      outputs=outputs,
                      sends=[dict(target="source", observed_ordinal=ordinal, remove=True)])
        return call("project.plan_session_repair", dict(snapshot_id=report["snapshot_id"], policy=policy))

    removal = plan_for([])
    require(removal["executable"] and len(removal["steps"]) == 1, removal.get("reasons"))
    level = it.read_send0_level()
    key, pending, refused, terminal = cancel_after(it, removal, lambda: not any(send_census(it)))
    require(compensated(key["idempotency_key"], pending, refused, terminal, drawn_strips(it), baseline)
            and level and it.read_send0_level() == level and send_settings(it, STEREO) == ("post_fader", STEREO)
            and not it.popup_windows(), ["Send compensation", terminal.get("saga_state")])
    results["send-remove"] = None
    plan = plan_for([dict(target="source", output=PAIR)])
    require(plan["executable"] and len(plan["steps"]) == 2
            and plan["steps"][1]["dependencies"] == [plan["steps"][0]["id"]], plan.get("reasons"))
    params = dict(idempotency_key=str(uuid.uuid4()), plan_id=plan["plan_id"], digest=plan["digest"], confirmed=True)
    pane = it.pane("mixer")
    require(it.get(pane, "AXValue") == 1, "Mixer not shown")
    observe_output = output_observer(it)
    front, start = it.front(), time.monotonic()
    request = it.submit("tools/call", {"name": "logic_project", "arguments": {
        "command": "apply_session_repair", "params": params}})
    wait_for(lambda: observe_output() == PAIR, 90)
    owned(it)
    it.ax.perform(pane, "AXPress")
    try:
        wait_for(lambda: it.get(pane, "AXValue") == 0)
        result = it.receive(request, limit=120)["result"]
        terminal, _ = it.record_reply("project.apply_session_repair", params, front, start, result)
    finally:
        if it.get(pane, "AXValue") == 0:
            it.ax.perform(pane, "AXPress")
            wait_for(lambda: it.get(pane, "AXValue") == 1)
    owned(it)
    observed = drawn_strips(it)
    # Keep the exact AX caption for the new physical route after decoding it independently.
    current, = [s for s in observed if s["name"] == info["source"]]
    expected = [dict(s, output=current["output"]) if s["name"] == info["source"] else s for s in baseline]
    # The first strip sent to Output 3-4 gives the Mixer one strip of that name (LB-233); every other one is compared.
    held = {s["name"] for s in baseline}
    made = [s["name"] for s in observed if s["name"] not in held]
    require(len(made) <= 1 and all(re.fullmatch(r"\D+3-4", name or "") for name in made), made)
    observed = [s for s in observed if s["name"] in held]
    changed = {b["name"] for a, b in zip(expected, observed) if a != b}
    for name, element in it.named_strips(it.mixer_area()) if changed else []:
        if name in changed:
            it.note(changed_strip=name, frame=it.ax.frame(element), out_of_view=out_of_view(it, it.ax.frame(element)), controls=[
                {key: it.get(child, key) for key in ("AXRole", "AXDescription", "AXTitle", "AXValue")} for child in it.ax.children(element)])
    require(output(it) == PAIR and stopped_after_loss(terminal, observed, expected)
            and send_settings(it, STEREO) == ("post_fader", STEREO) and not it.popup_windows(),
            [output(it), send_settings(it, STEREO), it.popup_windows(), terminal.get("saga_state"), len(terminal.get("steps") or []),
             [dict({key: [a.get(key), b.get(key)] for key in {*a, *b} if a.get(key) != b.get(key)}, of=a["name"])
              for a, b in zip(expected, observed) if a != b][:4], len(expected), len(observed)])


def equal_sends(it, info):
    """#2046. The parallel track already has two active Sends at the same level."""
    from session_fixture import select_track
    from recipe_runner import level_db
    name = info["parallel"]
    track = select_track(it, name)
    it.names["track0"] = it.names[f"track{track}"] = name
    first, second = [row[0] for row in it.read_strip(0, "sends")]
    require(first != second and first["kind"] == second["kind"] == "bus", [first, second])
    def occupied():
        return [i for i, used in enumerate(send_census(it)) if used]
    owned(it)
    it.call("mixer.set_send_output_verified", dict(target_ref=it.reference(track), ordinal=occupied()[1],
            expected_current=second, destination=first, replace_existing=True))
    def read_pair():
        owned(it)
        require(it.read_strip(0, "sends") == [[first, False]] * 2, "not a pair")
        require([level_db(x) for x in it.read_strip(0, "levels")] == ["-12", "-12"], "unequal levels")
        return [send_settings(it, first, occurrence=i) for i in range(2)]
    before = read_pair()
    want = "pre_fader" if before[1][0] != "pre_fader" else "post_fader"
    body, refused = it.call("mixer.set_send_mode_verified", dict(target_ref=it.reference(track),
                            ordinal=occupied()[1], expected_current=before[1][0], mode=want))
    after = read_pair()
    require(not refused and body.get("state") == "A" and after == [before[0], (want, first)],
            [before, after, body.get("verification_checkpoint")])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--session", type=Path, help="session_build cache directory")
    parser.add_argument("--tail", action="store_true", help="only the points from the side chain on")
    parser.add_argument("--head", action="store_true", help="only the points up to the graph of the receivers")
    parser.add_argument("--last", action="store_true", help="only the lost readback on the flat fixture")
    parser.add_argument("--equal-sends", action="store_true", help="only the equal Send pair of #2046")
    args = parser.parse_args()
    results = {}
    failure = "not reached"
    it = None
    opened = False
    folder = None
    copy = None

    def timeout(*_):
        raise TimeoutError("probe time limit")

    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(510 if args.equal_sends else 2250)
    try:
        from session_fixture import copy as copy_session, report_window, unexpected

        args.out.mkdir(parents=True)
        it = RoutingLive(args.binary, args.out, False)
        it.tail, it.head = args.tail, args.head
        require(it.L.logic_pid() and it.osa("get count of documents") == "0", "need empty running Logic")
        it.start()
        folder = args.out.resolve() / "fixture"
        folder.mkdir()
        path, facts = copy_session(folder, args.session)
        fixture = Path(path).resolve(strict=True)
        require(fixture.is_dir() and fixture.suffix == ".logicx", fixture)
        require(it.osa("get count of documents") == "0", "fixture still open")
        it.note(fixture=facts)
        copy = args.out.resolve() / "Routing291.logicx"
        require(not copy.is_relative_to(fixture), "output is inside fixture")
        shutil.copytree(fixture, copy)
        it.copy = copy
        it.held = None
        it.pinned_document = str(copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=15)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        locale = it.locale()
        it.note(locale=locale)
        require(locale in ("en-US", "ko-KR"), locale)
        if args.equal_sends:
            with it.mixer_for_read(), report_window(it):
                equal_sends(it, facts)
                results["equal-sends"] = None
        elif not args.last:
            with it.mixer_for_read(), report_window(it):
                exercise(it, results, facts)
        if not args.head and not args.equal_sends:
            it.close_own()
            flat = folder / "LostReadback291.logicx"
            shutil.copytree(Path(facts["flat"]), flat)
            it.held = None
            it.copy = flat
            it.pinned_document = str(flat)
            subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(flat)], check=True, timeout=15)
            it.bring(it.L.LOGIC_BUNDLE)
            it.ready()
            with it.mixer_for_read(), report_window(it):
                unreadable_after(it, facts, results)
            results["unreadable-after"] = None
    except Exception as error:
        failure = unexpected(it, error) if it else location(error)
    finally:
        signal.alarm(65)
        try:
            if it and it.server:
                it.server.stdin.close()
                try:
                    it.server.wait(10)
                except subprocess.TimeoutExpired:
                    it.server.terminate()
                    it.server.wait(5)
            if folder is not None:
                it.close_own()
            if copy is not None and copy.exists():
                shutil.rmtree(copy)
            if folder is not None and folder.exists():
                shutil.rmtree(folder)
            if it:
                it.record.close()
            if opened:
                results["cleanup"] = None
        except Exception as error:
            results["cleanup"] = location(error)
        signal.alarm(0)
    passed = 0
    points = [p for p in POINTS if p in (HEAD if args.head else TAIL if args.tail else ("unreadable-after", "cleanup") if args.last else POINTS)]
    if args.equal_sends:
        points = ["equal-sends", "cleanup"]
    for point in points:
        problem = results.get(point, failure)
        if problem is None:
            passed += 1
            print("PASS", point)
        else:
            print("FAIL", point, " ".join(problem.split())[:900])
    print(f"RESULT {passed}/{len(points)}")
    return int(passed != len(points))


if __name__ == "__main__":
    raise SystemExit(main())
