#!/usr/bin/env python3
"""Logic 13 English, clean disposable profile, full bar.beat.division.tick display.
Running this consents to two persistent assignments (channel 16 CC 98 and 35).
Disconnect other controllers. Run under LIVE.lock with no projects open.
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import time
import traceback
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from recipe_runner import FIXTURE, Live, TYPIST, read_table

SPLIT_PROJECT = "LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT"
POINTS = ("consent", "apply_metronome", "apply_split", "check_metronome", "check_split",
          "toggle", "restore", "wrong_project", "piano_roll", "text_entry", "ambiguous_selection",
          "split", "repeat_split", "cleanup")
COMMANDS = {98: "Toggle Metronome Click", 35: "Split Regions/Events at Playhead Position"}


def require(condition, detail):
    if not condition:
        raise RuntimeError(str(detail))


def packets(it):
    require(it.listener.poll() is None, "MIDI listener exited")
    return [s for s in (it.out / "midi.txt").read_text().splitlines() if not s.startswith("MCU:")]


def window_state(it):
    app = it.app()
    windows = it.get(app, "AXWindows")
    focus = it.get(app, "AXFocusedUIElement")
    return dict(front=it.front(), focus=it.get(focus, "AXRole") if focus is not None else None,
                windows=None if windows is None else [
        dict(title=it.get(w, "AXTitle"), document=it.get(w, "AXDocument"),
             modal=it.get(w, "AXModal"), focused=w == it.get(app, "AXFocusedWindow"))
        for w in windows])


def control_reading(it):
    window = it.window()  # pinned by AXDocument to our copy
    # Logic 13's English census has AXToolbar > AXGroup > AXCheckBox.
    # The shared reader returns only the first labelled group's direct children.
    boxes = it.L.control_bar_boxes(it.ax, window) or []
    legacy = it.L.target_box(boxes, "transportMetronomeControl")
    controls = []
    pending = deque([(window, 0)])
    while pending:
        node, depth = pending.popleft()
        role = it.get(node, "AXRole")
        if role in ("AXPopover", "AXSheet", "AXMenu"):
            continue
        identifier = it.get(node, "AXIdentifier") or ""
        if identifier.startswith("controlBar/") or role == "AXCheckBox":
            status, value = it.ax.f["AXUIElementCopyAttributeValue"](node, "AXValue", None)
            controls.append(dict(id=identifier, role=role, title=it.get(node, "AXTitle"),
                                 description=it.get(node, "AXDescription"), status=status,
                                 value=repr(value), type=type(value).__name__))
            if identifier == "controlBar/metronomeButton":
                controls[-1]["bit"] = int(value) if not status and value in (0, 1) else None
        if depth < 4:
            pending.extend((child, depth+1) for child in it.ax.children(node))
    targets = [c for c in controls if "bit" in c]
    value = None
    if len(targets) == 1 and targets[0]["role"] == "AXCheckBox":
        value = targets[0]["bit"]
    return value, dict(window=it.get(window, "AXTitle"), document=it.get(window, "AXDocument"),
                       legacy=legacy, direct_boxes=[(name, repr(v)) for name, v, _ in boxes],
                       controls=controls, targets=targets)


def click(it):
    for attempt in range(3):
        value, reading = control_reading(it)
        it.note(metronome=reading, attempt=attempt+1)
        if value is not None:
            return value
        if len(reading["targets"]) > 1 or attempt == 2:
            break
        time.sleep(.2)
    # Diagnostic only. No server response can substitute for a missing native bit.
    try:
        transport = it.send("resources/read", {"uri": "logic://transport/state"}, limit=10)
        it.note(transport_diagnostic=transport)
    except Exception as error:
        it.note(transport_diagnostic_error=repr(error))
    raise RuntimeError("metronome unreadable " + json.dumps(reading, default=str, ensure_ascii=False))


def failure(it, error):
    trace = traceback.extract_tb(error.__traceback__)
    frame = trace[-2] if len(trace) > 1 and trace[-1].name == "require" else trace[-1]
    try:
        state = window_state(it)
    except Exception as diagnostic:
        state = {"window_read_error": repr(diagnostic)}
    try:
        state["tracks"] = tracks_page(it)
    except Exception as diagnostic:
        state["tracks_read_error"] = repr(diagnostic)
    it.note(exception=traceback.format_exc(), **state)
    return f"{frame.filename}:{frame.lineno} {error!r} {json.dumps(state, default=str, ensure_ascii=False)}"


def observe_row(it, window, cc):
    # Read the filtered outline while the server owns it. Only the same AXRow counts.
    fields = []
    outlines = []
    pending = deque([window])
    while pending:
        e = pending.popleft()
        role = it.get(e, "AXRole")
        if role == "AXOutline":
            outlines.append(e)
        else:
            pending.extend(it.ax.children(e))
        if role in ("AXTextField", "AXSearchField") and it.get(e, "AXValue") == COMMANDS[cc]:
            fields.append(e)
        if outlines and fields:
            break
    if not outlines or not fields:
        return False
    rows = it.get(outlines[0], "AXRows") or it.ax.children(outlines[0])
    if len(rows) > 80:
        return False
    matches = []
    for row in rows:
        if it.get(row, "AXRole") != "AXRow":
            continue
        values = [str(it.get(cell, "AXValue") or "").strip().rstrip("*").strip()
                  for cell, _ in it.ax.walk(row, 3) if it.get(cell, "AXRole") == "AXStaticText"]
        if COMMANDS[cc] in values:
            matches.append(values)
    return len(matches) == 1 and any(re.fullmatch(rf"CC {cc} \(127\)(?: \(\+\d+\))?", v) for v in matches[0])


def setup(it, pool, mode, consent=True):
    app = it.app()
    def windows():
        seen = it.get(app, "AXWindows")
        require(seen is not None, "Logic window census unreadable")
        return list(seen)

    initial, start = windows(), len(packets(it))
    require(initial, "cannot observe initial Logic windows")
    before = click(it) if consent else None
    changes = [before]
    if consent and mode == "apply":
        button, = [node for node, _ in it.ax.walk(it.window(), 4)
                   if it.get(node, "AXIdentifier") == "controlBar/metronomeButton"
                   and it.get(node, "AXRole") == "AXCheckBox"]
    params = dict(mode=mode)
    if consent:
        params["consent"] = "true"
    call = pool.submit(it.call, "system.setup_midi_key_commands", params)
    opened, observed = False, set()
    while not call.done():
        if consent and mode == "apply":
            bit = it.get(button, "AXValue")
            if bit in (0, 1) and bit != changes[-1]:
                changes.append(int(bit))
        for window in windows():
            if window not in initial:
                opened = True
                if mode == "check":
                    for cc in COMMANDS.keys() - observed:
                        if observe_row(it, window, cc):
                            observed.add(cc)
        time.sleep(.01)
    reply, refused = call.result()
    time.sleep(.2)
    sent = packets(it)[start:]
    it.note(mode=mode, opened=opened, observed=sorted(observed), sent=sent, metronome_bits=changes)
    final = windows()
    require(final and len(final) == len(initial) and all(w in initial for w in final),
            "setup window census changed or unreadable")
    if consent:
        after = click(it)
        if changes[-1] != after:
            changes.append(after)
        require(after == before, ("metronome not restored", before, after))
    if not consent:
        require(refused and reply.get("error") == "consent_required" and reply.get("write_attempted") is False
                and not opened and not sent, (opened, sent, reply))
    elif mode == "apply":
        expected = ["BF627F", "BF627F", "BF6200", "BF627F", "BF6200", "BF237F"]
        require(opened and not refused and sent == expected and changes == [before, 1-before, before]
                and reply.get("bound_operations") == ["transport.toggle_metronome"]
                and reply.get("source_unverified_operations") == ["edit.split"],
                (opened, sent, changes, reply))
    else:
        require(observed == set(COMMANDS) and not refused and not sent
                and reply.get("catalog_count") == 6
                and {"transport.toggle_metronome", "edit.split"} <= set(reply.get("source_unverified_operations", [])),
                (observed, sent, reply))


def pump_events():
    # NSWorkspace activation updates need a running main loop during the wait.
    from Foundation import NSDate, NSRunLoop
    NSRunLoop.currentRunLoop().runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(.1))


def launch_services_front():
    asn = subprocess.run(["lsappinfo", "front"], capture_output=True, text=True, timeout=2).stdout.strip()
    return subprocess.run(["lsappinfo", "info", "-only", "pid", asn],
                          capture_output=True, text=True, timeout=2).stdout.strip()


def typist_state(it):
    pid = it.typist.pid
    status = it.typist.poll()
    app = it.ax.f["AXUIElementCreateApplication"](pid)
    window = it.get(app, "AXFocusedWindow")
    field = it.get(app, "AXFocusedUIElement")
    title = it.get(window, "AXTitle") if window is not None else None
    role = it.get(field, "AXRole") if field is not None else None
    owned = window is not None and field is not None and it.get(field, "AXWindow") == window
    front = it.AppKit.NSWorkspace.sharedWorkspace().frontmostApplication()
    actual = front.processIdentifier() if front is not None else None
    return dict(expected_pid=pid, front_pid=actual, bundle=front.bundleIdentifier() if front is not None else None,
                exit_status=status, title=title, focus=role, field_in_window=owned,
                ready=status is None and actual == pid and title == "Recipe typing" and role == "AXTextArea" and owned)


def bring_typist(it, limit=15):
    if it.typist is None:
        it.typist = subprocess.Popen(["/usr/bin/python3", "-c", TYPIST, str(it.out / "typed.txt")])
    end = time.monotonic() + limit
    previous = None
    activation = None
    while True:
        state = typist_state(it)
        if state != previous:
            it.note(typist=state, activation=activation)
            previous = state
        if state["ready"]:
            return
        if state["exit_status"] is not None or time.monotonic() >= end:
            state["activation"] = activation
            try:
                state["launch_services"] = launch_services_front()
                if state["bundle"] == "com.apple.python3":
                    front = it.ax.f["AXUIElementCreateApplication"](state["front_pid"])
                    window = it.get(front, "AXFocusedWindow")
                    state["front_title"] = it.get(window, "AXTitle") if window is not None else None
            except (OSError, subprocess.SubprocessError) as error:
                state["diagnostic_error"] = repr(error)
            it.note(typist_timeout=state)
            raise RuntimeError(f"Typing window not ready {state}")
        if state["front_pid"] != it.typist.pid:
            app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.typist.pid)
            if app is not None:
                activation = bool(app.activateWithOptions_(2))
        pump_events()


def background(it, pool, op, params, expected, internal=None):
    from Foundation import NSDate, NSRunLoop
    bring_typist(it)
    def check_focus():
        if internal is not None:
            verify_internal_focus(it, project_window, internal)

    if internal is not None:
        project_window = it.window()
        check_focus()
    app = it.AppKit
    center = app.NSWorkspace.sharedWorkspace().notificationCenter()
    activations = []

    def activated(note):
        activations.append(note.userInfo()[app.NSWorkspaceApplicationKey].processIdentifier())

    watch = center.addObserverForName_object_queue_usingBlock_(
        app.NSWorkspaceDidActivateApplicationNotification, None, None, activated)
    try:
        loop = NSRunLoop.currentRunLoop()
        start = len(packets(it))
        typing = typist_state(it)
        require(typing["ready"], ("lost typing focus before dispatch", typing))
        call = pool.submit(it.type_while, lambda: it.call(op, params))
        stayed = True
        while not call.done():
            loop.runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(.01))
            stayed &= it.stayed()
            check_focus()
        reply, refused = call.result()
        loop.runUntilDate_(NSDate.dateWithTimeIntervalSinceNow_(.2))
        sent = packets(it)[start:]
        check_focus()
        arrived = it.arrived()
        typing = typist_state(it)
        it.note(op=op, typist=typing, activations=activations, stayed=stayed, sent=sent, typed=it.sent, arrived=arrived)
        require(typing["ready"] and stayed and it.stayed() and all(pid == it.typist.pid for pid in activations)
                and it.sent and arrived, ("focus or typing", typing, activations, it.sent, arrived))
        require(sent == expected, (op, "MIDI", sent))
        if expected:
            require(not refused and reply.get("verified") is True, (op, reply.get("state"), reply.get("hint")))
        else:
            require(refused and reply.get("write_attempted") is False, (op, "missing refusal"))
    finally:
        center.removeObserver_(watch)


def regions(it, items=None):
    rows = []
    headers = [it.ax.frame(header) for header in it.headers()]
    require(headers and all(headers), "missing track bounds")
    for region in (it.regions() if items is None else items):
        name, help_text = (it.get(region, k) for k in ("AXDescription", "AXHelp"))
        frame = it.ax.frame(region)
        require(name and help_text and frame, "unreadable region")
        mid = frame[1] + frame[3]/2
        track, = [i for i, (_, y, _, h) in enumerate(headers) if y <= mid < y+h]
        rows.append((track, name, " ".join(help_text.split())))
    return rows


def selection(it, stage, expected=None):
    items = it.regions()
    rows = regions(it, items)
    flags, details = [], []
    for item, row in zip(items, rows):
        status, value = it.ax.f["AXUIElementCopyAttributeValue"](item, "AXSelected", None)
        flags.append(bool(value) if status == 0 and value in (0, 1) else None)
        details.append(dict(row=row, frame=it.ax.frame(item), status=status,
                            selected=repr(value), type=type(value).__name__))
    it.note(selection_stage=stage, expected=expected, observed=details)
    if expected is not None:
        require(rows == expected, ("region identity changed", stage, expected, details))
        require(None not in flags, ("unreadable selection", stage, details))
    return rows, items, flags


def select_exact(it, rows, indices):
    # AXSelected is a toggle. Clear unwanted selections before adding any,
    # and never repeat a write when its effect is unknown.
    wanted = [i in indices for i in range(len(rows))]
    focus(it)
    _, items, flags = selection(it, "before selection", rows)
    for i in sorted(range(len(rows)), key=wanted.__getitem__):
        if flags[i] == wanted[i]:
            continue
        status = it.ax.set(items[i], "AXSelected", True)
        it.note(selection_toggle=i, status=status, wanted=wanted)
        for _ in range(5):
            time.sleep(.1)
            _, items, flags = selection(it, "after toggle", rows)
            if flags[i] == wanted[i]:
                break
        require(flags[i] == wanted[i], ("selection toggle failed", i, status, wanted, flags))
    focus(it)
    _, _, flags = selection(it, "after focus", rows)
    require(flags == wanted, ("selection mismatch", wanted, flags, rows))


def extent(row):
    match = re.match(r"Region starts at (\d+) bars? and ends at (\d+) bars? ?, MIDI region(?:\.|$)", row[2])
    require(match, row[2])
    return tuple(map(int, match.groups()))


def focus(it):
    area = it.inside(8, "AXGroup", "trackContentExplicit")
    require(area is not None, "Tracks content missing")
    group = it.get(area, "AXParent")
    require(group is not None and it.get(group, "AXRole") == "AXScrollArea", "Tracks scroll missing")
    for _ in range(6):
        group = it.get(group, "AXParent")
        role = it.get(group, "AXRole") if group is not None else None
        if role == "AXGroup":
            break
        require(role == "AXSplitGroup", ("Tracks ancestor", role))
    else:
        raise RuntimeError("Tracks group missing")
    it.ax.set(group, "AXFocused", True)
    time.sleep(.5)
    require(it.get(it.app(), "AXFocusedUIElement") == group, "Tracks group did not keep focus")


def tracks_page(it):
    area = it.inside(8, "AXGroup", "trackContentExplicit")
    require(area is not None, "Tracks content missing")
    scroll = it.get(area, "AXParent")
    require(scroll is not None, "Tracks viewport missing")
    axes = [(it.get(e, "AXOrientation"), it.get(e, "AXEnabled"), it.get(e, "AXValue"))
            for e in it.ax.children(scroll) if it.get(e, "AXRole") == "AXScrollBar"]
    panes = {}
    for name in ("mixer", "editors", "smartControls"):
        button = it.pane(name)
        panes[name] = it.get(button, "AXValue") if button is not None else None
    zoom = [(it.get(e, "AXDescription"), it.get(e, "AXValue")) for e, _ in it.ax.walk(it.window(), 5)
            if it.get(e, "AXRole") == "AXSlider" and it.get(e, "AXDescription") in ("Horizontal Zoom", "Vertical Zoom")]
    return dict(axes=axes, viewport=it.ax.frame(scroll), content=it.ax.frame(area),
                mixer_visible=it.read_mixer_visible(), panes=panes, zoom=zoom,
                headers=[it.ax.frame(h) for h in it.headers()])


def show_all(it):
    require(it.get(it.app(), "AXFocusedWindow") == it.window(), "fixture lost focus before fitting Tracks")
    it.note(before_fit=tracks_page(it))
    # Zoom alone left only 104 points of vertical space in the December run.
    it.fit_rail()

    def hide_box():
        boxes = [e for e, _ in it.ax.walk(it.window(), 8) if it.get(e, "AXRole") == "AXCheckBox"
                 and (it.get(e, "AXDescription") or "").split("   ")[0] == "Show/Hide Hidden Tracks"]
        require(len(boxes) <= 1, "ambiguous Hide control")
        return it.get(boxes[0], "AXValue") if boxes else None

    if hide_box() != 1:
        menu = it.get(it.app(), "AXMenuBar")
        track, = [e for e in it.ax.children(menu) if it.get(e, "AXTitle") == "Track"]
        toggle, = [e for sub in it.ax.children(track) for e in it.ax.children(sub)
                   if it.get(e, "AXTitle") == "Toggle Hide View"]
        require(it.get(toggle, "AXEnabled") == 1 and it.ax.perform(toggle, "AXPress") == 0,
                "Toggle Hide View unavailable")
        time.sleep(.5)
    require(hide_box() == 1, "cannot confirm Show/Hide Hidden Tracks")
    slider, = [e for e, _ in it.ax.walk(it.window(), 5)
               if it.get(e, "AXRole") == "AXSlider" and it.get(e, "AXDescription") == "Horizontal Zoom"]
    it.ax.set(slider, "AXValue", 0.0)
    time.sleep(.5)
    page = tracks_page(it)
    it.note(after_fit=page)
    axes = page["axes"]
    require(page["viewport"] and page["content"], ("missing Tracks geometry", page))
    x, y, w, h = page["viewport"]
    left, top, width, height = page["content"]
    require(len(axes) == 2 and {a[0] for a in axes} == {"AXHorizontalOrientation", "AXVerticalOrientation"}
            and all(enabled == 0 and value in (0, 1) for _, enabled, value in axes)
            and width > 0 and height > 0 and x <= left and y <= top
            and left + width <= x + w and top + height <= y + h,
            ("incomplete Tracks page", page))


def verify_internal_focus(it, project_window, internal):
    current = it.get(it.app(), "AXFocusedUIElement")
    require(internal is not None and current == internal and it.get(it.app(), "AXFocusedWindow") == project_window,
            ("internal focus changed", window_state(it)))


def wrong_focus(it, pool, before, point):
    it.bring(it.L.LOGIC_BUNDLE)
    focus(it)
    if point == "piano_roll":
        it.steps([{"call": "navigate.toggle_view", "params": {"view": "piano_roll"}}], {})
        tab, = [e for e, _ in it.ax.walk(it.window(), 5) if it.get(e, "AXRole") == "AXRadioButton"
                and it.get(e, "AXDescription") == "Piano Roll" and it.get(e, "AXValue") == 1]
        pane = it.get(it.get(tab, "AXParent"), "AXParent")
        require(it.get(pane, "AXRole") == "AXGroup" and
                not any(it.L.matches(it.get(e, "AXDescription"), "trackContentExplicit")
                        for e, _ in it.ax.walk(pane, 8)), "cannot isolate Piano Roll pane")
        it.ax.set(pane, "AXFocused", True)
        time.sleep(.3)
        internal = it.get(it.app(), "AXFocusedUIElement")
        require(any(e == internal for e, _ in it.ax.walk(pane, 10)), "Piano Roll lacks focus")
    else:
        header = it.headers()[before[0][0]]
        internal, = [e for e in it.ax.children(header) if it.get(e, "AXRole") == "AXTextField"]
        it.ax.set(internal, "AXFocused", True)
        time.sleep(.3)
        require(it.get(internal, "AXFocused") == 1 and it.get(internal, "AXSelectedTextRange") is not None,
                "track name is not in text entry")
    verify_internal_focus(it, it.window(), internal)
    it.note(case=point, **window_state(it))
    _, _, flags = selection(it, point, before)
    require(flags == [True, False], (point, "selection changed", flags))
    background(it, pool, "edit.split", {}, [], internal)
    require(regions(it) == before, (point, "arrangement changed"))
    it.bring(it.L.LOGIC_BUNDLE)
    if point == "piano_roll":
        it.steps([{"call": "navigate.toggle_view", "params": {"view": "piano_roll"}}], {})
    focus(it)


def prepare(it):
    it.bring(it.L.LOGIC_BUNDLE)
    it.learn()
    states = read_table()["states"]
    it.steps(states["region"], states)
    require(len(regions(it)) == 1, "need one original fixture region")
    it.steps([{"call": "edit.duplicate"}, {"regions": "all"}, {"call": "edit.join"}], states)
    joined, _, _ = selection(it, "joined")
    target, = joined
    start, end = extent(target)
    require(start + 1 < end, (start, end))
    it.steps([{"call": "edit.duplicate"}], states)
    selection(it, "duplicated")
    it.steps([{"call": "transport.goto_position", "params": {"position": f"{start+1}.1.1.1"}}], states)
    selection(it, "positioned")
    show_all(it)
    before, _, flags = selection(it, "fitted")
    require(len(before) == 2 and before[0] == target and before.count(target) == 1,
            ("fixture target mismatch", target, before, flags))
    select_exact(it, before, [0])
    return before


def open_copy(it, path):
    it.copy = path
    it.pinned_document = str(path)
    it.held = None
    subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(path)], check=True, timeout=20)
    it.ready()


def start_server(it, project=None):
    previous = os.environ.pop(SPLIT_PROJECT, None)
    try:
        if project is not None:
            os.environ[SPLIT_PROJECT] = str(project)
        it.start()
        it.note(server_pid=it.server.pid, split_project=project)
    finally:
        os.environ.pop(SPLIT_PROJECT, None)
        if previous is not None:
            os.environ[SPLIT_PROJECT] = previous


def exercise(it, pool, passed):
    it.note(version=it.read_logic_version(), locale=it.locale(), project=str(it.copy))
    require(it.read_logic_version().startswith("13.") and it.locale() == "en-US", "need English Logic 13")
    setup(it, pool, "apply", False)
    passed.add("consent")
    for mode in ("apply", "check"):
        setup(it, pool, mode)
        passed.update((f"{mode}_metronome", f"{mode}_split"))
    original = click(it)
    for point, wanted in [("toggle", 1-original), ("restore", original)]:
        background(it, pool, "transport.toggle_metronome", {}, ["BF627F", "BF6200"])
        observed = click(it)
        require(observed == wanted, (point, observed, wanted))
        passed.add(point)
    project = it.out / "Split.logicx"
    before = prepare(it)
    require(it.copy != project and it.get(it.app(), "AXFocusedWindow") == it.window(),
            "wrong-project fixture not focused")
    background(it, pool, "edit.split", {}, [])
    require(before == regions(it), "wrong project changed arrangement")
    passed.add("wrong_project")
    it.bring(it.L.LOGIC_BUNDLE)
    require(it.read_document_count() == 1 and it.osa("get path of every document") == str(it.copy),
            "cannot prove ownership of first fixture")
    it.close_own()
    open_copy(it, project)
    before = prepare(it)
    for point in ("piano_roll", "text_entry"):
        wrong_focus(it, pool, before, point)
        passed.add(point)
    it.bring(it.L.LOGIC_BUNDLE)
    select_exact(it, before, [0, 1])
    background(it, pool, "edit.split", {}, [])
    require(before == regions(it), "ambiguous selection changed arrangement")
    passed.add("ambiguous_selection")
    arrangement = before
    for point, target in zip(("split", "repeat_split"), before):
        arrangement = split_once(it, pool, arrangement, target, original, move=point == "repeat_split")
        passed.add(point)


def split_once(it, pool, before, target, original, *, move):
    it.bring(it.L.LOGIC_BUNDLE)
    start, end = extent(target)
    require(start + 1 < end and before.count(target) == 1, target)
    if move:
        it.steps([{"call": "transport.goto_position", "params": {"position": f"{start+1}.1.1.1"}}], {})
    select_exact(it, before, [before.index(target)])
    background(it, pool, "edit.split", {}, ["BF237F", "BF2300"])
    after = regions(it)
    it.note(before=before, target=target, after=after)
    pieces = after.copy()
    for other in before:
        if other != target:
            require(other in pieces, ("unrelated region changed", other))
            pieces.remove(other)
    require(all(r[:2] == target[:2] for r in pieces)
            and sorted(map(extent, pieces)) == [(start, start+1), (start+1, end)]
            and click(it) == original, pieces)
    return after


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir(parents=True)
    it = Live(args.binary, out, True, True)
    copies = (out / "Other.logicx", out / "Split.logicx")
    passed, errors = set(), []
    def timeout(*_):
        raise TimeoutError("six-minute execution limit")
    signal.signal(signal.SIGALRM, timeout)
    signal.alarm(360)
    try:
        require(it.L.logic_pid() and it.read_document_count() == 0, "start Logic with no documents")
        for path in copies:
            shutil.copytree(FIXTURE, path)
        it.listen_key_commands = True
        it.listen()
        open_copy(it, copies[0])
        start_server(it, copies[1])
        with ThreadPoolExecutor(max_workers=1) as pool:
            exercise(it, pool, passed)
    except Exception as error:
        errors.append(failure(it, error))
    finally:
        signal.alarm(0)
        for process in (it.server, it.typist, it.listener):
            if process and process.poll() is None:
                try:
                    if process is it.server:
                        process.stdin.close()
                    else:
                        process.terminate()
                    process.wait(5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        try:
            if it.copy is not None and it.copy.exists():
                path = json.dumps(str(it.copy), ensure_ascii=False)
                script = f'''tell application "Logic Pro"
                    close (every document whose path is {path}) saving no
                    return count of (every document whose path is {path})
                end tell'''
                require(it.L.logic_pid(), "Logic quit before close could be observed")
                closed = subprocess.run(["osascript", "-e", script], timeout=25, check=True,
                                        capture_output=True, text=True)
                require(closed.stdout.strip() == "0", "fixture still open")
            for path in copies:
                if path.exists():
                    shutil.rmtree(path)
            passed.add("cleanup")
        except Exception as error:
            errors.append(failure(it, error))
        it.record.close()
    detail = " ".join(" ".join(errors).split())
    failed = next((point for point in POINTS if point not in passed), None)
    for point in POINTS:
        if point in passed:
            print("PASS", point)
        elif point == failed or point == "cleanup":
            print("FAIL", point, detail)
        else:
            print("FAIL", point, "not run after", failed)
    print(f"RESULT {len(passed)}/{len(POINTS)}")
    return int(len(passed) != len(POINTS))


if __name__ == "__main__":
    raise SystemExit(main())
