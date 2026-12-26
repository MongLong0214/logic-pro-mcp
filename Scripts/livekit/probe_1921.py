#!/usr/bin/env python3
"""Under logic-run.sh, Logic running with no documents. Repeat in each locale.
--previous points at the same locale's earlier atlas.json. Never replay a raw
action just because AX advertised it (Delete, Record, Save, etc.).
"""
import argparse
from contextlib import contextmanager, nullcontext
from datetime import datetime, timezone
import json
import os
import hashlib
import re
from collections import Counter
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time
import traceback

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from Scripts import ui_flows as ui
from Scripts.livekit.recipe_runner import FIXTURE, Live, RowTiming, fill, read_table, unmet


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def diagnostic(it, error):
    frames = traceback.extract_tb(error.__traceback__)
    place = f"{Path(frames[-1].filename).name}:{frames[-1].lineno}" if frames else "unknown"
    detail = f"{place} {type(error).__name__} {error}"
    if it is None:
        return detail
    try:
        window = it.window_evidence()
        if not it.record.closed:
            it.note(exception="".join(traceback.format_exception(type(error), error, error.__traceback__)),
                    window=window)
        return f"{detail} AX={window}"
    except (AttributeError, RuntimeError, ValueError, OSError) as secondary:
        return f"{detail} AX unreadable {secondary}"


def describe(it, element):
    return dict(frame=it.ax.frame(element), **{key: it.get(element, "AX" + key)
                for key in ("Role", "Identifier", "Title", "Description", "Enabled", "Value", "ValueDescription")})


@contextmanager
def recipe_context(it, operation):
    # Live.row uses the per-row state normally supplied by recipe_runner.run_rows.
    it.prepared, it.share_next = None, False
    it.timing = RowTiming(time.monotonic(), operation)
    try:
        yield
    finally:
        it.timing.switch(None)
        it.timing = None


def insert_params(plugin):
    params = dict(track=0, plugin_name=plugin, slot=1, confirmed=True)
    if plugin in ("ChromaVerb", "Gain"):
        # The first audio strip is mono. Preserve its channel count.
        params["configuration"] = "mono"
    return params


def mute_value(value):
    if value in (0, 1):
        return int(value)
    if isinstance(value, str):
        state = {"off": 0, "on": 1, "끔": 0, "켬": 1}.get(value.casefold())
        if state is not None:
            return state
    raise RuntimeError(f"unknown mixer mute value {value!r}")


def new_track(before, after, selected, prior_headers, headers):
    index, = selected
    require(len(after) == len(before) + 1 and 0 <= index < len(after) and after[index]
            and after[:index] + after[index + 1:] == before, "new instrument track not uniquely selected")
    if after.count(after[index]) > 1:
        # Logic may create a second Deluxe Classic. Never infer its identity from the name.
        require(len(headers) == len(after) and headers[index] not in prior_headers
                and headers[:index] + headers[index + 1:] == prior_headers, "new header identity unproved")
    return index


@contextmanager
def header_space(it):
    # The saved Mixer's upper edge leaves only 110 pt for four headers.
    shown = it.read_mixer_visible()
    try:
        if shown:
            owned(it)
            it.ax.perform(it.pane("mixer"), "AXPress")
            require(it.settle("mixer_visible", lambda value: not value) is False, "Mixer still visible")
        it.note(header_frames=[it.ax.frame(h) for h in it.headers()], window=it.window_evidence())
        yield
    finally:
        if shown and not it.read_mixer_visible():
            owned(it)
            it.ax.perform(it.pane("mixer"), "AXPress")
            require(it.settle("mixer_visible", bool), "Mixer did not return")


def owned(it):
    require(it.read_document_count() == 1 and Path(it.osa("get path of front document")).resolve() == it.copy,
            "lost fixture ownership")
    require(it.front() == it.L.LOGIC_BUNDLE, "Logic not frontmost")
    return it.window()


def capabilities(it, element):
    action_rc, names = it.ax.f["AXUIElementCopyActionNames"](element, None)
    set_rc, writable = it.ax.f["AXUIElementIsAttributeSettable"](element, "AXValue", None)
    return dict(actions=sorted(names) if action_rc == 0 and names is not None else None,
                settable=bool(writable) if set_rc == 0 and writable is not None else None, status=[action_rc, set_rc])


def matches(spec, fields):
    if "identifier" in spec:
        return fields["identifier"] == spec["identifier"]
    mode = spec["match"]
    for key in spec["reads"] or ("title", "description"):
        actual = fields.get(key)
        if not isinstance(actual, str) or not actual:
            continue
        text = actual.casefold()
        for item in spec["labels"]:
            label = item.casefold()
            if not label:
                continue
            if mode == "contains" and label in text:
                return True
            if mode == "prefix" and text.startswith(label):
                return True
            if mode == "template" and "%@" in label:
                start, end = label.split("%@", 1)
                if text.startswith(start) and text.endswith(end):
                    return True
            if mode == "exact" and text.strip() == label.strip():
                return True
            if text == label:
                return True
    return False


def crawl(it, locale):
    app = it.app()
    menu = it.get(app, "AXMenuBar")
    windows = it.get(app, "AXWindows")
    require(menu and windows, "menu bar or windows unreadable")
    atlas = ui.registry()["atlas"][locale]
    rows = ui.flows(locale)
    index = {k: [] for k in sorted(atlas.keys() | rows.keys())}
    by_role = {}
    for key, spec in atlas.items():
        for role in spec.get("roles") or ["*"]:
            by_role.setdefault(role, []).append((key, spec))
    menus, direct = {}, {}
    for name, row in rows.items():
        spec = row["find"]
        if "menu" in spec:
            menus.setdefault(tuple(spec["menu"]), []).append(name)
        if "role" in spec:
            direct.setdefault("AX" + spec["role"].removeprefix("AX"), []).append((name, spec))
    nodes = []
    browser = rows["track.set_instrument"]["find"]
    replace = browser["controls"][-1]
    search = browser["steps"][0]["role"]
    result = browser["steps"][-1]

    def visit(e, parent, path, ancestors, context):
        require(len(ancestors) < 80 and len(nodes) < 50000, "AX tree truncated")
        role = it.get(e, "AXRole")
        require(role, "unreadable AX role")
        fields = {k: it.get(e, "AX" + k.capitalize()) for k in ("identifier", "title", "description", "help")}
        candidates = by_role.get(role, []) + by_role["*"]
        if any("value" in spec.get("reads", ()) for _, spec in candidates):
            fields["value"] = it.get(e, "AXValue")
        hits = {key for key, spec in candidates if matches(spec, fields)}
        title, description = fields["title"], fields["description"]
        if replace in context and (role == search or role == result["scope"]
                                   or (role == result["role"] and result["scope"] in ancestors)):
            hits.add("track.set_instrument")
        if role in ("AXMenuBarItem", "AXMenuItem"):
            path += ((title or "").replace("\xa0", " "),)
        if role == "AXMenuItem":
            hits.update(menus.get(path, ()))
        for name, spec in direct.get(role, []):
            scope = spec["scope"]
            if scope == "track header row":
                if "AXLayoutItem" not in ancestors or "AXLayoutArea" in ancestors:
                    continue
            elif scope == "mixer strip":
                if "AXLayoutArea" not in ancestors or "AXLayoutItem" not in ancestors:
                    continue
            elif scope == "control bar":
                if "AXToolbar" not in ancestors and not spec.get("identifier"):
                    continue
            elif scope != "bounce" and scope not in context:
                continue
            if "identifier" in spec:
                if fields["identifier"] == spec["identifier"]:
                    hits.add(name)
            elif spec.get("policy") in hits:
                hits.add(name)
            elif (spec.get("title") or spec.get("description") or False) in (title, description):
                hits.add(name)
            elif "description_regex" in spec and description in ui.release_keys([description or ""], locale):
                hits.add(name)
        # Menu history, project titles, AXHelp and row names can be private.
        # Save matched keys and ancestry, never arbitrary strings from Logic.
        info = dict(role=role, subrole=it.get(e, "AXSubrole"), ancestors=list(ancestors),
                    matches=sorted(hits), selector=fingerprint({
                        k: fields.get(k) for k in ("identifier", "title", "description", "help", "value")
                        if hits and (k in ("identifier", "title", "description")
                                     or any(k in atlas.get(h, {}).get("reads", ()) for h in hits))}),
                    **capabilities(it, e))
        here = len(nodes)
        nodes.append(dict(info, parent=parent))
        for key in hits:
            index[key].append(info)
        children = it.ax.children(e)
        if role == "AXGroup" and any(it.get(c, "AXIdentifier") == replace for c in children):
            context += (replace,)
        for child in children:
            visit(child, here, path, ancestors + (role,), context + (title, description))

    for root in [menu, *windows]:
        visit(root, None, (), (), ())
    for name, row in rows.items():
        for key in row["find"].get("controls", []):
            index[name].extend(index[key])
    for key, spec in atlas.items():
        for info in index[key]:
            info.setdefault("definitions", {})[key] = fingerprint(spec)
    return nodes, index


def worklist(old, current):
    if old is None:
        return sorted(current["controls"])
    require(old["locale"] == current["locale"], "cannot compare different locales")
    changed = set(ui.changed(old["controls"], current["controls"]))
    changed.update(ui.changed(old.get("definitions", {}), current.get("definitions", {})))
    changed.update(ui.changed(old.get("dependencies", {}), current.get("dependencies", {})))
    while True:
        affected = {k for k, deps in current.get("dependencies", {}).items() if changed.intersection(deps)}
        if affected <= changed:
            break
        changed.update(affected)
    return sorted(changed)


def rect(it, element):
    x, y, width, height = it.ax.frame(element)
    return x, y, x + width, y + height


def focus_radio(it, locale, i):
    spec = ui.find("track_focus", locale)
    radio, = [c for c in it.ax.children(it.headers()[i]) if it.get(c, "AXRole") == "AX" + spec["role"]
              and spec["title"] in (it.get(c, "AXTitle"), it.get(c, "AXDescription"))]
    return radio


def attempt(it, stamp, name, path, resolve, expected, observe):
    owned(it)
    element = resolve()
    before = observe()
    require(before is not None and before != expected and it.get(element, "AXEnabled") == 1,
            f"{name} unsafe initial state {before}")
    caps = capabilities(it, element)
    if path == "AXPress":
        require(path in (caps["actions"] or []), f"{name} {caps}")
        rc = it.ax.perform(element, path)
    else:
        require(path == "AXValue" and caps["settable"], f"{name} {caps}")
        rc = it.ax.set(element, path, expected)
    end = time.monotonic() + 2
    after = observe()
    while after != expected and time.monotonic() < end:
        time.sleep(.075)
        after = observe()
    entry = dict(stamp, control=name, path=path, status=rc, before=before, expected=expected,
                 observed=after, verified=after == expected, capabilities=caps)
    with (it.out / "evidence.jsonl").open("a") as log:
        print(json.dumps(entry, ensure_ascii=False), file=log)
    return after


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True, ensure_ascii=False, default=str).encode()).hexdigest()


def pending(previous, current, rows):
    changed = set(worklist(previous, current))
    outcomes = (previous or {}).get("outcomes", {})
    todo = {}
    for key, row in rows.items():
        plans = row["preferred"] + ([row["fallback"]] if row["fallback"] else [])
        missing = [p["path"] for p in plans if key in changed or outcomes.get(key, {}).get(p["path"]) is not True]
        if missing:
            todo[key] = missing
    return todo


def native_driver(it, locale):
    """Attach the pipeline to the one verified fixture without activating or opening any app."""
    import objc
    from Scripts.score_rebuild import logic
    driver = object.__new__(logic.UI)
    pid = it.L.logic_pid()
    app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(pid)
    driver.bind(app, logic.axb.AX(pid))
    driver.locale, driver.initial, driver.locate = locale, [], None
    driver.path = it.copy
    driver.window_ref = owned(it)
    driver.own = objc.pyobjc_id(driver.window_ref)
    def active():
        require(it.front() == it.L.LOGIC_BUNDLE and it.L.logic_pid() == pid, "lost fixture process")
    driver.active = active
    driver.at(driver.own)
    return driver


def refusal(driver, target, foreign=None):
    """Keep the production tap and real AX geometry. Intercept the OS event sink."""
    from Scripts.score_rebuild import logic
    from unittest.mock import patch
    with patch.object(logic.Q, "CGEventPost") as post:
        try:
            if foreign is None:
                driver.tap(driver.own, target)
            else:
                original = driver.hit
                # Supply a different owner at the very same target coordinate.
                def hit(root, pos, element):
                    return original(root, pos, element) if root == driver.ax.app else (0, ui.target_hit(0, foreign, element, driver.same))
                with patch.object(driver, "hit", side_effect=hit):
                    driver.tap(driver.own, target)
        except RuntimeError as exc:
            return post.call_count == 0 and ("obscured" if foreign is not None else "not_visible") in str(exc)
    return False


def record(it, stamp, control, path, before, expected, observed, **extra):
    entry = dict(stamp, control=control, path=path, before=before, expected=expected, observed=observed,
                 verified=before != expected and observed == expected, **extra)
    with (it.out / "evidence.jsonl").open("a") as log:
        print(json.dumps(entry, ensure_ascii=False, default=str), file=log)
    require(entry["verified"], f"{control} expected {expected}, saw {observed}")


def toggle_trial(it, driver, stamp, name, path, resolve, observe, target):
    import objc
    from unittest.mock import patch
    before = observe()
    require(before != target, "no state transition")
    def read_value():
        raw = it.get(resolve(), "AXValue")
        return mute_value(raw) if name == "mixer_mute" else raw

    it.note(control=name, path=path, target=describe(it, resolve()))
    original = read_value()
    require(original in (0, 1), "unknown toggle value")
    caps = capabilities(it, resolve())
    require(caps["actions"] is not None and caps["settable"] is not None, "unknown toggle capabilities")
    refs = []
    recovered = []

    def element():
        refs.append(resolve())
        require(it.get(refs[-1], "AXEnabled") == 1, "toggle disabled")
        return objc.pyobjc_id(refs[-1])

    def check():
        require(observe() in (before, target), "unexpected neighbor change")

    def dispatch(desired):
        owned(it)
        if path == "coordinate_click":
            # Reproduce Logic acknowledging a press but doing nothing. Only
            # the real click, including reveal and both hit tests, can land.
            with patch.object(driver, "press", return_value=None) as swallowed, \
                    patch.object(driver, "settable", return_value=False), \
                    patch.object(driver, "click", wraps=driver.click) as click:
                driver.drive_toggle(name, driver.own, element, desired, check)
                require(swallowed.call_count == click.call_count == 1, "recovery path not taken")
        elif path == "AXPress":
            require(path in caps["actions"], "AXPress unavailable")
            if name in ("track_focus", "track_mute"):
                with patch.object(driver, "click", wraps=driver.click) as click:
                    driver.drive_toggle(name, driver.own, element, desired, check)
                    recovered.append(bool(click.call_count))
            else:
                driver.press(element, driver.own)
        else:
            require(path == "AXValue" and caps["settable"], "AXValue unavailable")
            driver.at(driver.own)
            driver.write(element(), "Value", bool(desired))
        time.sleep(.65)

    dispatch(1 - original)
    seen = observe()
    require(seen == target and read_value() == 1 - original, f"read {seen}, wanted {target}")
    if name == "track_focus":
        initial, = before["selected"]
        driver.drive_toggle(name, driver.own, lambda: element_for_focus(it, stamp, initial, refs), 1)
        time.sleep(.5)
    else:
        dispatch(original)
    require(observe() == before and read_value() == original, "restoration failed")
    if any(recovered):
        it.note(**stamp, control=name, path=path, swallowed=True, recovered=True,
                before=before, expected=target, observed=seen, restored=observe())
        raise RuntimeError("press swallowed, pipeline click recovered and restored the exact rows")
    record(it, stamp, name, path, before, target, seen, capabilities=caps)


def element_for_focus(it, stamp, index, refs):
    import objc
    refs.append(focus_radio(it, stamp["locale"], index))
    return objc.pyobjc_id(refs[-1])


def pane_visible(it, spec):
    groups = it.ax.children(owned(it))
    require(groups and all(it.get(g, "AXRole") for g in groups), "unreadable window children")
    panes = [g for g in groups if it.get(g, "AXRole") == "AXGroup" and it.get(g, "AXDescription") == spec["pane"]]
    require(len(panes) <= 1, "ambiguous pane")
    if panes:
        require(it.ax.children(panes[0]) and ui.inside(rect(it, panes[0]), rect(it, it.window())), "pane hidden or clipped")
    return bool(panes)


def product_pane(it, stamp, view):
    name = "view.toggle_" + view
    spec = ui.find(name, stamp["locale"])
    initial = pane_visible(it, spec)
    for desired in (not initial, initial):
        owned(it)
        it.call("navigate.toggle_view", {"view": view})
        end = time.monotonic() + 3
        while time.monotonic() < end and pane_visible(it, spec) != desired:
            time.sleep(.1)
        record(it, stamp, name, "Accessibility", not desired, desired, pane_visible(it, spec))


def stop_server(it):
    if it.server:
        it.server.stdin.close()
        try:
            it.server.wait(10)
        except subprocess.TimeoutExpired:
            it.server.kill()
            it.server.wait(5)
        it.server = None


def isolated(it, path):
    from unittest.mock import patch
    stop_server(it)
    allowed = [name for name, channels in ui.swift_tables()[0].items() if path not in channels]
    with patch.dict(os.environ, LOGIC_MCP_DEBUG_ONLY_CHANNEL=path,
                    LOGIC_MCP_DEBUG_ONLY_CHANNEL_PASS=",".join(allowed)):
        it.start()


def witnessed(it, offset, control, path):
    # A release build ignores the channel restriction. Require the debug
    # router's execution witness as well as a separate AX observation.
    with (it.out / "server.stderr").open("rb") as log:
        log.seek(offset)
        return f"atlas-channel {control} {path}".encode() in log.read().splitlines()


def product_mute(it, stamp, path):
    tracks = it.read_tracks()
    require(tracks[0] and tracks.count(tracks[0]) == 1, "no unique track zero")
    before = it.read_mutes()
    changed = sorted(set(before) ^ {0})
    for original, expected in [(before, changed), (changed, before)]:
        owned(it)
        require(it.read_tracks() == tracks and it.read_mutes() == original, "mute owner changed")
        it.call("tracks.mute", dict(index=0, enabled=0 in expected))
        seen = it.settle("mutes", lambda x: x == expected)
        require(it.read_tracks() == tracks, "mute track changed")
        record(it, stamp, "track.set_mute", path, original, expected, seen)


def routed_trials(it, stamp, todo, report, deadline, trial):
    rows = ui.flows(stamp["locale"])
    multiple = {k for k, _ in trials(rows, todo) if len(rows[k]["preferred"]) > 1}
    direct = {"transport.toggle_cycle": product_cycle, "track.set_mute": product_mute}
    channels = sorted({p for key in multiple | direct.keys() for p in todo.get(key, [])})
    for path in channels:
        if time.monotonic() >= deadline:
            return
        isolated(it, path)
        for key, dispatch in direct.items():
            def check():
                offset = (it.out / "server.stderr").stat().st_size
                dispatch(it, stamp, path)
                require(witnessed(it, offset, key, path), "channel restriction not confirmed")
            trial(key, path, check)
        keys = [k for k in multiple if path in todo[k]]
        if time.monotonic() < deadline:
            run_trials(it, stamp, keys, report, deadline, path)


def product_cycle(it, stamp, path):
    def value():
        box = it.pane("cycle")
        require(box is not None, "cycle absent")
        return it.get(box, "AXValue")

    initial = value()
    require(initial in (0, 1), "cycle unreadable")
    for expected in (1 - initial, initial):
        owned(it)
        before = value()
        require(before == 1 - expected, "cycle changed before dispatch")
        it.call("transport.toggle_cycle")
        end = time.monotonic() + 3
        while value() != expected and time.monotonic() < end:
            time.sleep(.08)
        seen = value()
        with (it.out / "evidence.jsonl").open("a") as log:
            print(json.dumps(dict(stamp, control="transport.toggle_cycle", path=path, before=before,
                                  expected=expected, observed=seen, verified=seen == expected)), file=log)
        require(seen == expected, f"cycle expected {expected}, read {seen}")


# Only fixture-local recipes with an independent observer. Clipboard, recording,
# file panels, device setup and application lifecycle need their own isolation.
READINGS = {"regions", "regions_selected", "region_names", "tracks", "tracks_selected",
            "marker_count", "markers", "mixer_visible", "zoom", "windows", "chords",
            "master", "strip2.automation", "strip0.sends", "strip0.inserts",
            "send0_bypass", "send0_level", "send0_mode", "threshold"}
EXPECTATIONS = {"equals", "delta", "adds", "removes", "differs", "grows"}


def trials(rows, todo):
    keys = {rows[k]["find"]["operation"]: k for k in todo if k in rows and "operation" in rows[k]["find"]}
    return [(keys[r["op"]], r) for r in read_table()["recipes"]
            if r["op"] in keys and r["read"] in READINGS
            and r["op"] not in {"edit.cut", "edit.paste", "edit.bounce_in_place", "midi.import_file",
                                "tracks.record_sequence", "tracks.sort_verified"}
            and r["expect"].keys() & EXPECTATIONS and r["expect"].get("differs") is not False
            and not r.get("apart")]


def target_matches(read, params, observed):
    if read == "send0_level":
        match = re.fullmatch(r"\s*([+-]?\d+(?:\.\d+)?)\s*dB\s*", str(observed).replace("−", "-"))
        return bool(match and float(match[1]) == float(params["level_db"]))
    if read == "chords":
        return (params.get("beat", 1) == 1 and len(observed) == 1
                and tuple(observed[0]) == (params["root"] + " " + params["quality"], params["bar"]))
    return False


def verified_change(expect, before, after):
    independent = {key: value for key, value in expect.items() if key in EXPECTATIONS}
    if isinstance(after, list) and any("chord group" in str(x).lower() or "코드 그룹" in str(x) for x in after):
        return False
    return (bool(independent.keys() - {"differs"}) and before is not None and after is not None and before != after
            and not unmet(independent, before, after, {}))


class AtlasLive(Live):
    def read_chords(self):
        path = ["trackMenuBar", "chordTrackGlobalTracksMenuItem", "chordTrackMenuItem"]
        hidden = self.chord_track() is None
        if hidden:
            self.press_menu(path)
            time.sleep(1)
        try:
            lane = self.chord_track()
            require(lane is not None, "no chord lane")
            out = []
            for group in self.ax.children(lane):
                if self.get(group, "AXRole") not in ("AXGroup", "AXLayoutItem"):
                    continue
                desc = self.get(group, "AXDescription") or ""
                name = re.fullmatch(r"(?:chord group|코드 그룹) (.+)", desc, re.I)
                help_text = self.get(group, "AXHelp") or ""
                start = re.search(r"\bbar\s+(\d+)|(\d+)\s*마디", help_text, re.I)
                require(name and start and not re.search(r"\d", help_text[:start.start()]), "unknown chord start")
                remainder = help_text[start.end():]
                require(not re.search(r"\b(?:beat|division|tick)\s+\d|\d+\s*(?:박|분할|틱)", remainder, re.I),
                        "non-bar chord position")
                out.append((name[1].capitalize(), int(start[1] or start[2])))
            return out
        finally:
            if hidden:
                self.press_menu(path)

    def read_send0_level(self):
        tracks = self.read_tracks()
        require(tracks[0] == self.names["track0"] and tracks.count(tracks[0]) == 1, "send owner changed")
        levels = self.read_strip(0, "levels")
        require(len(levels) == len(self.read_strip(0, "sends")) == 1, "ambiguous send")
        return levels[0]


def recipe_verified(recipe, expected, before, after):
    read = recipe["read"]
    if before is None or after is None or before == after:
        return False
    if read == "send0_level":
        return target_matches(read, recipe["params"], after) and not target_matches(read, recipe["params"], before)
    if read == "chords":
        old, new = Counter(before), Counter(after)
        return not old - new and target_matches(read, recipe["params"], list((new - old).elements()))
    if read == "mixer_visible":
        return isinstance(before, bool) and after is (not before)
    return verified_change(expected, before, after)


def run_trials(it, stamp, todo, report, deadline, forced=None):
    rows = ui.flows(stamp["locale"])
    selected = [(k, r) for k, r in trials(rows, todo) if forced or len(rows[k]["preferred"]) == 1]
    if not selected:
        return
    states = read_table()["states"]
    owned(it)
    it.names["copy"] = str(it.copy)
    it.learn()
    it.names["region_count"] = len(it.regions())
    for i, (control, recipe) in enumerate(selected):
        if time.monotonic() > deadline:
            report("recipe-limit", False, f"{len(selected) - i} unmeasured")
            break
        owned(it)
        original = it.overlays()
        require(not original, "unexpected overlay before recipe")
        try:
            offset = (it.out / "server.stderr").stat().st_size
            with recipe_context(it, recipe["op"]):
                wrong, lost, before, after = it.row(recipe, states)
            expected = fill(recipe["expect"], it.names)
            verified = recipe_verified(recipe, expected, before, after) and not wrong and not lost
            # The chosen channel is unknowable from an independent UI reading
            # when the operation can take several routes.
            paths = rows[control]["preferred"]
            path = forced or paths[0]["path"]
            if forced and not witnessed(it, offset, control, forced):
                verified = False
                wrong.append("no restricted channel witness")
            entry = dict(stamp, control=control, path=path, verified=verified, before=before,
                         observed=after, read=recipe["read"], expected=expected,
                         requested=recipe.get("params", {}), wrong=wrong, lost=lost)
            with (it.out / "evidence.jsonl").open("a") as log:
                print(json.dumps(entry, ensure_ascii=False, default=str), file=log)
            it.atlas_snapshot["outcomes"][control][path] = bool(verified)
            if not verified:
                report(control + "/" + path, False, f"{recipe['read']} {before!s:.100} -> {after!s:.100} {wrong} {lost}")
        except (RuntimeError, ValueError, AttributeError, KeyError, TypeError, StopIteration, AssertionError) as exc:
            path = forced or rows[control]["preferred"][0]["path"]
            report(control + "/" + path, False, diagnostic(it, exc))
            lost = ["exception"]
        finally:
            it.cleanup(original)
            it.pinned_document = str(it.copy)
        if lost:
            reopen_fixture(it)
            if forced:
                isolated(it, forced)
            it.learn()
            it.names["region_count"] = len(it.regions())


def guard_trials(it, driver, stamp, report):
    import objc
    locale = stamp["locale"]
    zoom = it.get(it.arrange_control("AXSlider", "verticalZoomSlider"), "AXValue")
    require(zoom is not None, "zoom unreadable")
    try:
        it.vertical_zoom(1.0)
        radios = [focus_radio(it, locale, i) for i in range(len(it.headers()))]
        clipped = [r for r in radios if it.ax.frame(r) and not ui.inside(rect(it, r), rect(it, owned(it)))]
        report("offscreen-refusal", bool(clipped) and refusal(driver, objc.pyobjc_id(clipped[0])),
               "missing clipped target or event posted")
    finally:
        it.vertical_zoom(zoom)
    with header_space(it):
        radio = focus_radio(it, locale, 0)
        target = objc.pyobjc_id(radio)
        driver.reveal(target, driver.own)
        require(driver.hit(driver.ax.app, driver.point(target, driver.own), target) == (0, True), "wrong app hit")
        foreign = it.ax.f["AXUIElementCreateApplication"](os.getpid())
        status, pid = it.ax.f["AXUIElementGetPid"](foreign, None)
        require(status == 0 and pid == os.getpid() and pid != driver.pid, "no distinct AX owner")
        report("wrong-hit-refusal", refusal(driver, target, objc.pyobjc_id(foreign)), "foreign target received event")


def first_strip(it):
    tracks = it.read_tracks()
    require(tracks[0] and tracks.count(tracks[0]) == 1, "ambiguous first track")
    strip, = [e for e in it.ax.children(it.mixer_area()) if it.get(e, "AXRole") == "AXLayoutItem"
              and it.strip(e)["name"] == tracks[0]]
    return strip


def header_trial(it, driver, stamp, key, path):
    with header_space(it):
        test_toggle(it, driver, stamp, key, path)


def test_toggle(it, driver, stamp, key, path):
    locale = stamp["locale"]
    spec = ui.find(key, locale)
    if key in ("track_mute", "track_focus"):
        selected, = it.read_tracks_selected()
        index = next(i for i in range(len(it.headers())) if i != selected)
        def observe():
            return dict(names=it.read_tracks(), selected=it.read_tracks_selected(), mutes=it.read_mutes())
        initial = observe()
        require(all(initial["names"]) and len(set(initial["names"])) == len(initial["names"]), "ambiguous tracks")
        if key == "track_focus":
            resolve = lambda: focus_radio(it, locale, index)
            target = dict(initial, selected=[index])
        else:
            resolve = lambda: it.mute_box(index)
            target = dict(initial, mutes=sorted(set(initial["mutes"]) ^ {index}))
        toggle_trial(it, driver, stamp, key, path, resolve, observe, target)
        return

    def resolve():
        if key == "cycle":
            element, = [e for e, _ in it.ax.walk(it.window(), 5) if it.get(e, "AXIdentifier") == spec["identifier"]
                        and it.get(e, "AXRole") == "AXCheckBox"]
        elif key == "eq_bypass":
            group, = [e for e in it.ax.children(first_strip(it)) if it.get(e, "AXDescription") == spec["scope"]]
            element, = [e for e in it.ax.children(group) if it.get(e, "AXRole") == "AXCheckBox"
                        and spec["title"] in (it.get(e, "AXTitle"), it.get(e, "AXDescription"))]
        else:
            element, = [e for e in it.ax.children(first_strip(it)) if it.get(e, "AXRole") == spec["role"]
                        and spec["description"] == it.get(e, "AXDescription")]
        return element

    def value():
        seen = it.get(resolve(), "AXValue")
        if key == "mixer_mute":
            return mute_value(seen)
        require(seen in (0, 1), "unreadable " + key)
        return int(seen)

    with it.mixer_for_read(key != "cycle"):
        it.note(control=key, path=path, initial=describe(it, resolve()), window=it.window_evidence())
        toggle_trial(it, driver, stamp, key, path, resolve, value, 1 - value())


def view_kind(labels, value, title, tables, rows, described):
    names = {kind for kind in ("Editor", "Controls") for text in (value, title)
             if isinstance(text, str) and labels.matches(text, "pluginWindow" + kind + "ViewMenuItem")}
    require(len(names) <= 1, f"conflicting view labels {names}")
    if tables == 1 and rows and "Editor" not in names:
        return "Controls"
    if not tables and not rows and described and "Controls" not in names:
        return "Editor"
    raise RuntimeError(f"unknown editor view value={value!r} title={title!r} tables={tables} rows={rows} sliders={described}")


@contextmanager
def controls_view(it, window):
    def inspect():
        nodes = [(e, it.get(e, "AXRole")) for e, _ in it.ax.walk(window, 12)]
        buttons = [e for e, role in nodes if role == "AXMenuButton"]
        tables = [e for e, role in nodes if role == "AXTable"]
        rows = sum(len(it.get(table, "AXRows") or []) for table in tables)
        sliders = [it.get(e, "AXDescription") for e, role in nodes if role == "AXSlider"]
        it.note(editor=describe(it, window), switchers=[describe(it, b) for b in buttons],
                tables=len(tables), rows=rows, sliders=sliders[:40])
        button, = [e for e in buttons if it.L.matches(it.get(e, "AXDescription") or "", "pluginWindowViewSwitcher")]
        kind = view_kind(it.L, it.get(button, "AXValue"), it.get(button, "AXTitle"),
                         len(tables), rows, sum(bool(name) for name in sliders))
        return button, kind

    def change(button, kind):
        owned(it)
        it.ax.perform(button, "AXPress")
        time.sleep(.5)
        items = [e for e, _ in it.ax.walk(button, 5) if it.get(e, "AXRole") == "AXMenuItem"]
        it.note(editor_menu=[describe(it, e) for e in items])
        item, = [e for e in items if it.L.matches(it.get(e, "AXTitle") or "", "pluginWindow" + kind + "ViewMenuItem")
                 and it.get(e, "AXEnabled") == 1]
        it.ax.perform(item, "AXPress")
        time.sleep(.8)
        require(inspect()[1] == kind, "editor view unchanged")

    button, before = inspect()
    if before == "Controls":
        yield
    else:
        change(button, "Controls")
        try:
            yield
        finally:
            button, current = inspect()
            require(current == "Controls", "editor changed before restoration")
            change(button, before)


@contextmanager
def editor(it, plugin):
    """Borrow an existing exact slot or install one on the disposable first audio track."""
    def slots():
        strips = ([first_strip(it)] if plugin != "Sampler" else
                  [s for s in it.ax.children(it.mixer_area()) if it.get(s, "AXRole") == "AXLayoutItem"
                   and it.strip(s)["name"] == it.sampler_track])
        return [b for strip in strips for g in it.ax.children(strip) if it.get(g, "AXDescription") == plugin
                for b in it.ax.children(g) if it.get(b, "AXRole") == "AXButton"
                and it.L.matches(it.get(b, "AXDescription"), "pluginSlotOpenControl")]

    inserted = False
    opened = None
    original = it.strip(first_strip(it))["inserts"]
    try:
        if not slots() and plugin not in ("Channel EQ", "Sampler"):
            require(original == [("Channel EQ", False)] or original == [["Channel EQ", False]], "unexpected insert state")
            owned(it)
            it.call("mixer.insert_plugin", insert_params(plugin))
            time.sleep(.6)
            require(sorted(n for n, _ in it.strip(first_strip(it))["inserts"]) == sorted(["Channel EQ", plugin]),
                    "insert failed")
            inserted = True
        button, = slots()
        it.note(plugin=plugin, open_button=describe(it, button))
        baseline = list(it.get(it.app(), "AXWindows"))
        owned(it)
        it.ax.perform(button, "AXPress")
        time.sleep(1.3)
        it.note(plugin=plugin, windows=[describe(it, w) for w in it.get(it.app(), "AXWindows")])
        opened, = [w for w in it.get(it.app(), "AXWindows") if w not in baseline
                   and not it.get(w, "AXModal") and not it.get(w, "AXDocument")]
        require(any(it.get(e, "AXValue") == plugin for e, _ in it.ax.walk(opened, 5)
                    if it.get(e, "AXRole") == "AXStaticText"), "unexpected editor")
        with controls_view(it, opened):
            yield opened
    finally:
        if opened is not None:
            owned(it)
            it.ax.perform(it.get(opened, "AXCloseButton"), "AXPress")
            time.sleep(.45)
            require(opened not in it.get(it.app(), "AXWindows"), "editor still open")
        if inserted:
            owned(it)
            it.call("mixer.remove_plugin", dict(track=0, slot=1, plugin_name=plugin, confirmed=True))
            require(it.strip(first_strip(it))["inserts"] == original, "original inserts not restored")


def parameter(it, window, spec, locale):
    found = []
    for e, _ in it.ax.walk(window, 12):
        if it.get(e, "AXRole") != spec["role"]:
            continue
        name = it.get(e, "AXDescription")
        if spec.get("description_regex"):
            matched = bool(ui.release_keys([name or ""], locale))
        else:
            matched = name == spec.get("description", spec.get("label"))
        if matched:
            found.append(e)
    if not found:
        for row, _ in it.ax.walk(window, 12):
            if it.get(row, "AXRole") != "AXRow":
                continue
            cells = [e for e, _ in it.ax.walk(row, 4)]
            labels = [(it.get(e, "AXValue") or "").rstrip(":").strip() for e in cells
                      if it.get(e, "AXRole") == "AXStaticText"]
            match = (ui.release_keys(labels, locale) if spec.get("description_regex")
                     else spec.get("description", spec.get("label", "")).rstrip(":") in labels)
            if match:
                found.extend(e for e in cells if it.get(e, "AXRole") == spec["role"])
    result, = found
    return result


def room_trial(it, stamp, key, spec):
    with it.mixer_for_read(), editor(it, spec["scope"]) as window:
        def resolve():
            return parameter(it, window, spec, stamp["locale"])
        def select(value):
            owned(it)
            popup = resolve()
            caps = capabilities(it, popup)
            require("AXPress" in (caps["actions"] or []) and caps["settable"] is not None, "popup flags")
            before = it.get(popup, "AXValue")
            require(before and before != value, "no room change")
            it.ax.perform(popup, "AXPress")
            time.sleep(.5)
            item, = [e for e, _ in it.ax.walk(popup, 4) if it.get(e, "AXRole") == "AXMenuItem"
                     and it.get(e, "AXTitle") == value and it.get(e, "AXEnabled") == 1]
            it.ax.perform(item, "AXPress")
            time.sleep(.6)
            record(it, stamp, key, "AXPress", before, value, it.get(resolve(), "AXValue"), capabilities=caps)
        previous = it.get(resolve(), "AXValue")
        select(spec["option"])
        select(previous)


def slider_trial(it, stamp, key, spec):
    with it.mixer_for_read(), (nullcontext(first_strip(it)) if key == "mixer_fader" else editor(it, spec["scope"])) as window:
        def resolve():
            return parameter(it, window, spec, stamp["locale"])

        element = resolve()
        caps = capabilities(it, element)
        it.note(control=key, target=describe(it, element), capabilities=caps)
        require(caps["settable"] and caps["actions"] is not None, "no writable AXValue")
        raw, lo, hi, display = [it.get(element, "AX" + k) for k in ("Value", "MinValue", "MaxValue", "ValueDescription")]
        require(display and lo <= raw <= hi and lo < hi, "no slider range or display")
        step = (hi - lo) / 50 if hi - lo <= 2 else 1
        wanted = raw + step if raw + step <= hi else raw - step
        require(lo <= wanted <= hi, "unsafe step")
        def value():
            return it.get(resolve(), "AXValue")
        seen = attempt(it, stamp, key, "AXValue", resolve, wanted, value)
        changed = it.get(resolve(), "AXValueDescription")
        require(seen == wanted, "slider missed requested target")
        require(attempt(it, stamp, key, "AXValue", resolve, raw, value) == raw
                and it.get(resolve(), "AXValueDescription") == display, "slider restore failed")
        require(changed and changed != display, "display did not change")


def reopen_fixture(it):
    owned(it)
    require(not it.overlays(), "cannot reset fixture under an overlay")
    stop_server(it)
    it.close_own()
    require(it.osa("get count of documents") == "0", "fixture did not close")
    subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
    it.bring(it.L.LOGIC_BUNDLE)
    it.ready()
    owned(it)
    it.start()


def sampler_fixture(it, stamp, trial):
    from Scripts.score_rebuild.exchange import patch
    before = it.read_tracks()
    prior_headers = it.headers()
    require(before and all(before) and patch not in before, "ambiguous instrument baseline")
    owned(it)
    it.call("tracks.create_instrument")
    names = it.settle("tracks", lambda value: len(value) == len(before) + 1)
    selected = it.read_tracks_selected()
    headers = it.headers()
    it.note(control="sampler-fixture", before=before, after=names, selected=selected,
            new_headers=[i for i, h in enumerate(headers) if h not in prior_headers])
    index = new_track(before, names, selected, prior_headers, headers)
    owned(it)
    it.call("tracks.set_instrument", dict(index=index, expected_name=names[index], category="Bass", preset=patch))
    expected = names[:index] + [patch] + names[index + 1:]
    observed = it.settle("tracks", lambda value: value == expected)
    require(observed == expected and it.read_tracks_selected() == [index], "patch not on the selected track")
    trial("track.set_instrument", "Accessibility",
          lambda: record(it, stamp, "track.set_instrument", "Accessibility", names, expected, observed))
    it.sampler_track = patch
    spec = ui.find("sampler_release", stamp["locale"])
    trial("sampler_release", "AXValue", lambda: slider_trial(it, stamp, "sampler_release", spec))


def measure(it, previous, report, deadline):
    import objc
    from Foundation import NSBundle
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f, [
        ("AXUIElementCopyActionNames", b"i@o^@"), ("AXUIElementIsAttributeSettable", b"i@@o^Z"),
        ("AXUIElementGetPid", b"i@o^i"),
        ("AXUIElementCreateSystemWide", b"@"), ("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    locale = it.locale()
    app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.L.logic_pid())
    build = NSBundle.bundleWithURL_(app.bundleURL()).objectForInfoDictionaryKey_("CFBundleVersion")
    logic = dict(app="Logic Pro", version=it.read_logic_version(), build=str(build))
    require(locale in ui.LOCALES, f"unknown locale {locale}")
    stamp = dict(logic=logic, locale=locale, date=datetime.now(timezone.utc).isoformat())
    owned(it)
    nodes, controls = crawl(it, locale)
    rows = ui.flows(locale)
    definitions = {k: fingerprint(v) for k, v in {**ui.registry()["atlas"][locale], **rows}.items()}
    deps = {k: [*r["find"].get("controls", []), *r["find"].get("selectors", [])]
            + ([r["find"]["policy"]] if "policy" in r["find"] else []) for k, r in rows.items()}
    for file, bindings in ui.registry()["bindings"].items():
        if not file.startswith("Scripts/"):
            continue
        for site, actions in bindings.items():
            if "ui_flows.label(" in site:
                for action in actions:
                    definitions[action] = fingerprint([definitions[action], site])
    current = dict(stamp, nodes=nodes, controls=controls, definitions=definitions, dependencies=deps)
    todo = pending(previous, current, rows)
    outcomes = {k: {p: True for p, ok in group.items() if ok is True and p not in todo.get(k, [])}
                for k, group in (previous or {}).get("outcomes", {}).items() if k in rows}
    for k, paths in todo.items():
        outcomes.setdefault(k, {}).update(dict.fromkeys(paths, False))
    current["outcomes"] = outcomes
    it.atlas_snapshot, it.required = current, todo
    (it.out / "remeasure.json").write_text(json.dumps(todo, indent=2))
    report("windows-menus-inspector", all(controls[k] for k in (
        "track_focus", "bounce_project", "mixer_fader", "controlBar/inspectorButton")), f"{len(nodes)} nodes")
    unknown = Counter((c["role"], tuple(c["status"])) for c in nodes
                      if c["matches"] and (c["actions"] is None or c["settable"] is None))
    report("capabilities", not unknown, str(unknown))
    require(logic == ui.LOGIC, f"captured {logic}, no registered writes on this build")
    driver = native_driver(it, locale)

    def trial(key, path, action):
        if path not in todo.get(key, []) or time.monotonic() >= deadline:
            return
        try:
            owned(it)
            action()
            owned(it)
            outcomes[key][path] = True
        except (ValueError, RuntimeError, StopIteration, AssertionError) as exc:
            report(key + "/" + path, False, diagnostic(it, exc))
            owned(it)
            require(not it.overlays(), "unrestored overlay")

    try:
        if "coordinate_click" in todo.get("track_focus", []):
            try:
                guard_trials(it, driver, stamp, report)
            except (RuntimeError, StopIteration, ValueError) as exc:
                report("guard-check", False, diagnostic(it, exc))
                owned(it)
        for key in ("track_focus", "track_mute"):
            for path in todo.get(key, []):
                trial(key, path, lambda: header_trial(it, driver, stamp, key, path))
        for key in ("cycle", "eq_bypass", "mixer_mute"):
            for path in todo.get(key, []):
                trial(key, path, lambda: test_toggle(it, driver, stamp, key, path))
        for view in ("mixer", "inspector"):
            trial("view.toggle_" + view, "Accessibility", lambda: product_pane(it, stamp, view))
        for key in todo:
            spec = rows[key]["find"]
            if key == "chromaverb_room_type":
                trial(key, "AXPress", lambda: room_trial(it, stamp, key, spec))
            if spec.get("role") == "AXSlider" and key != "sampler_release":
                trial(key, "AXValue", lambda: slider_trial(it, stamp, key, spec))
        if ("sampler_release" in todo or "track.set_instrument" in todo) and time.monotonic() < deadline:
            try:
                sampler_fixture(it, stamp, trial)
            except (RuntimeError, ValueError, StopIteration) as exc:
                report("sampler-fixture", False, diagnostic(it, exc))
            reopen_fixture(it)
        routed_trials(it, stamp, todo, report, deadline, trial)
        if trials(rows, todo) and time.monotonic() < deadline:
            stop_server(it)
            it.start()
            run_trials(it, stamp, todo, report, deadline)
    finally:
        driver.ax.close()


def finish(it, results, report):
    snapshot = getattr(it, "atlas_snapshot", None)
    if not snapshot:
        return
    outcomes = snapshot["outcomes"]
    evidence = it.out / "evidence.jsonl"
    samples = [json.loads(line) for line in evidence.read_text().splitlines()] if evidence.exists() else []
    for key, paths in it.required.items():
        for path in paths:
            point = key + "/" + path
            attempts = [s for s in samples if (s["control"], s["path"]) == (key, path)]
            success = bool(attempts) and all(s["verified"] is True for s in attempts)
            success = success and results.get("cleanup", False) and results.get(point, outcomes[key][path])
            if path == "coordinate_click" and key == "track_focus":
                success = success and results.get("offscreen-refusal", False) and results.get("wrong-hit-refusal", False)
            outcomes[key][path] = success
            if point not in results:
                report(point, success, "unattempted or unverified path")
    for sample in samples:
        if not outcomes.get(sample["control"], {}).get(sample["path"]):
            sample["verified"] = False
    measured = json.loads(ui.FILE.read_text())
    ui.apply_evidence(measured, samples)
    (it.out / "ui-flows.json").write_text(json.dumps(measured, ensure_ascii=False))
    temp = it.out / "atlas.tmp"
    temp.write_text(json.dumps(snapshot, ensure_ascii=False))
    temp.replace(it.out / "atlas.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--previous", type=Path)
    args = parser.parse_args()
    results = {}

    def report(point, passed, detail=""):
        results[point] = bool(passed)
        print(("PASS " if passed else "FAIL ") + point + ("" if passed else " " + " ".join(str(detail).split())),
              flush=True)

    def stop(*_):
        raise TimeoutError("probe interrupted")

    it = None
    opened = copied = False
    for sig in (signal.SIGALRM, signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, stop)
    deadline = time.monotonic() + 410
    signal.alarm(480)
    try:
        out = args.out.resolve()
        out.mkdir(parents=True)
        previous = json.loads(args.previous.read_text()) if args.previous else None
        require(not os.environ.get("LOGIC_MCP_DEBUG_ONLY_CHANNEL"), "unexpected channel restriction")
        it = AtlasLive(args.binary, out, False)
        require(it.L.logic_pid() and it.osa("get count of documents") == "0", "need running Logic with no documents")
        it.copy = out / "Atlas.logicx"
        copied = True
        shutil.copytree(FIXTURE, it.copy)
        it.pinned_document = str(it.copy)
        opened = True
        subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
        it.bring(it.L.LOGIC_BUNDLE)
        it.ready()
        it.start()
        measure(it, previous, report, deadline)
    except Exception as exc:
        report("measurement", False, diagnostic(it, exc))
    finally:
        signal.alarm(105)
        try:
            if it:
                stop_server(it)
            if opened:
                count = it.osa("get count of documents")
                if count != "0":
                    require(count == "1" and Path(it.osa("get path of front document")).resolve() == it.copy,
                            "cannot verify fixture for cleanup")
                    require(not it.overlays(), "overlay still open")
                    it.close_own()
                require(it.osa("get count of documents") == "0", "cannot verify close")
            if copied and it.copy.exists():
                shutil.rmtree(it.copy)
            report("cleanup", True)
        except Exception as exc:
            report("cleanup", False, diagnostic(it, exc))
        finally:
            signal.alarm(0)
            if it:
                it.record.close()
    try:
        finish(it, results, report)
    except Exception as exc:
        report("qualification", False, diagnostic(it, exc))
    print(f"RESULT {sum(results.values())}/{len(results)}")
    return int(not all(results.values()))


if __name__ == "__main__":
    sys.exit(main())
