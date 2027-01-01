#!/usr/bin/env python3
"""Under logic-run.sh, Logic running with no documents. Repeat in each locale.
--previous points at the same locale's earlier atlas.json. Never replay a raw
action just because AX advertised it (Delete, Record, Save, etc.).
Publish with python3 -m Scripts.ui_flows --evidence */atlas.json: every part of both languages, a repeated control last.
"""
import argparse
from contextlib import ExitStack, contextmanager, nullcontext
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
from Scripts.livekit.recipe_runner import FIXTURE, NO_PROJECT, Live, RowTiming, fill, level_db, read_table, unmet, uses_logic13_behavior


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


class Unavailable(RuntimeError):
    """What Logic itself says about the control rules the route out. The text goes into the map."""


def diagnostic(it, error):
    frames = traceback.extract_tb(error.__traceback__)
    if len(frames) > 1 and frames[-1].name == "require" and frames[-1].filename == __file__:
        frames.pop()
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
        with ExitStack() as it.adjustments:
            yield
    finally:
        it.timing.switch(None)
        it.timing = None


def insert_params(plugin):
    params = dict(track=0, plugin_name=plugin, slot=1, confirmed=True)
    if plugin in ("ChromaVerb", "Gain", "Step FX", "Phat FX"):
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


def new_track(before, after, selected, prior_headers, headers, prior_selected=()):
    index, = selected
    require(len(after) == len(before) + 1 and 0 <= index < len(after) and after[index]
            and after[:index] + after[index + 1:] == before, "new instrument track not uniquely selected")
    if after.count(after[index]) > 1:
        # Logic may create a second Deluxe Classic. Never infer its identity from the name. It puts a new track below
        # the selected one and selects it, so a selection that went one row down names it, also when every header
        # was drawn again.
        require(list(prior_selected) == [index - 1] or len(headers) == len(after) and headers[index] not in prior_headers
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
    count = it.read_document_count()
    require(count == 1, f"lost fixture ownership: {count} documents open")
    front = Path(it.osa("get path of front document")).resolve()
    require(front == it.copy, f"lost fixture ownership: front document is {front.name}")
    require(it.front() == it.L.LOGIC_BUNDLE, "Logic not frontmost")
    return it.window()


AX_ATTRIBUTE_UNSUPPORTED = -25205


def capabilities(it, element):
    action_rc, names = it.ax.f["AXUIElementCopyActionNames"](element, None)
    set_rc, writable = it.ax.f["AXUIElementIsAttributeSettable"](element, "AXValue", None)
    # An element with no AXValue attribute answers "unsupported": it cannot be written. Other errors prove nothing.
    settable = (bool(writable) if set_rc == 0 and writable is not None
                else False if set_rc == AX_ATTRIBUTE_UNSUPPORTED else None)
    return dict(actions=sorted(names) if action_rc == 0 and names is not None else None,
                settable=settable, status=[action_rc, set_rc])


def press_roles(rows):
    """Roles for which the registry plans AXPress; only these need an advertised action list."""
    actions = ui.registry()["actions"]
    return {role for key, row in rows.items()
            if "AXPress" in [p["path"] for p in row["preferred"] + ([row["fallback"]] if row["fallback"] else [])]
            for role in actions[key]["roles"]}


def capability_unknown(node, pressed):
    """What the registry needs: AXValue settability always, the action list only where AXPress is planned."""
    return node["settable"] is None or (node["actions"] is None and node["role"] in pressed)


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


def census_selectors(locale):
    """Project only resource-backed labels outside the two action locales."""
    registry = ui.registry()
    if locale in ui.LOCALES:
        return registry["atlas"][locale], ui.flows(locale)
    controls = registry["controls"]
    atlas = {key: dict(spec, labels=controls[key]["labels"][locale])
             for key, spec in registry["atlas"]["en-US"].items()}
    commands = {c["id"]: c["ancestry"][locale] + [c["labels"][locale]] for c in registry["commands"]}
    rows = {}
    for key, row in ui.flows("en-US").items():
        action = registry["actions"][key]
        spec = {k: v for k, v in row["find"].items() if k in
                ("identifier", "role", "scope", "policy", "controls", "operation", "selectors")}
        if key == "track.set_instrument":
            spec["steps"] = row["find"]["steps"]
        if len(action["commands"]) == 1:
            spec["menu"] = commands[action["commands"][0]]
        if key in controls and len(controls[key]["labels"][locale]) == 1:
            spec["title"] = controls[key]["labels"][locale][0]
        rows[key] = dict(row, find=spec)
    return atlas, rows


def related_folds(forms, identifiers):
    return [path for path, form in sorted(forms.items())
            if set(identifiers).intersection(form.get("members", []))
            or any(identifier in identifiers for side in ("wide", "narrow")
                   for _, identifier, _ in form[side] if identifier)]


def crawl(it, locale, describe=None):
    describe = describe or capabilities
    app = it.app()
    menu = it.get(app, "AXMenuBar")
    windows = it.get(app, "AXWindows")
    require(menu or windows, "menu bar and windows unreadable")
    atlas, rows = census_selectors(locale)
    index = {k: [] for k in sorted(ui.registry()["controls"].keys() | atlas.keys() | rows.keys())}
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
        if fields["identifier"] in ui.registry()["controls"]:
            hits.add(fields["identifier"])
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
                    **describe(it, e))
        here = len(nodes)
        nodes.append(dict(info, parent=parent))
        for key in hits:
            index[key].append(info)
        children = it.ax.children(e)
        if role == "AXGroup" and any(it.get(c, "AXIdentifier") == replace for c in children):
            context += (replace,)
        for child in children:
            try:
                visit(child, here, path, ancestors + (role,), context + (title, description))
            except TimeoutError:
                raise
            except Exception as error:
                if len(nodes) >= 50000:
                    raise
                it.note(census_error=str(error), parent=here)
                nodes.append(dict(parent=here, error=str(error), matches=[]))

    for root in [menu, *(windows or [None])]:
        try:
            require(root is not None, "missing menu or window")
            visit(root, None, (), (), ())
        except TimeoutError:
            raise
        except Exception as error:
            nodes.append(dict(parent=None, matches=[], error=str(error)))
            it.note(census_error=str(error), parent=None)
    for name, row in rows.items():
        for key in ui.registry()["actions"][name]["controls"]:
            if key != name:
                index[name].extend(node for node in index[key] if name not in node["matches"])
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
    # Mixer strips read AXEnabled false always and work all the same (LB-190): the value read back decides.
    require(it.get(element, "AXEnabled") == 1 or name.startswith("mixer_"), f"{name} disabled, value {before}")
    require(before is not None and before != expected, f"{name} unsafe initial state {before}")
    caps = capabilities(it, element)
    if path == "AXPress":
        require(path in (caps["actions"] or []), f"{name} {caps}")
        it.tried = True
        rc = it.ax.perform(element, path)
    else:
        require(path == "AXValue" and caps["settable"], f"{name} {caps}")
        it.tried = True
        rc = it.ax.set(element, path, expected)
    end = time.monotonic() + 2
    after, last = observe(), before
    while after != expected and time.monotonic() < end:
        if path == "AXValue" and isinstance(after, float) and abs(after - expected) < abs(last - expected):
            # A written AXValue moves a slider of these editors one step towards the value, however far it is.
            last, end = after, time.monotonic() + 2
            rc = it.ax.set(resolve(), path, expected)
        else:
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
    supported = {(s["control"], s["path"]) for s in (previous or {}).get("evidence", [])
                 if s.get("verified") is True and s.get("date") and s.get("logic") == current.get("logic")
                 and s.get("locale") == current["locale"]}
    todo = {}
    for key, row in rows.items():
        plans = row["preferred"] + ([row["fallback"]] if row["fallback"] else [])
        missing = [p["path"] for p in plans if key in changed or outcomes.get(key, {}).get(p["path"]) is not True
                   or ("logic" in current and (key, p["path"]) not in supported)]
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
        require(it.get(refs[-1], "AXEnabled") == 1 or name in ("mixer_mute", "eq_bypass"), "toggle disabled")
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
            if path not in caps["actions"]:
                it.tried = True
                raise Unavailable("The control does not offer AXPress")
            if name in ("track_focus", "track_mute"):
                def recover(window, resolve):
                    # Record the failed press before the guarded click changes the row.
                    unpressed = observe()
                    require(read_value() == 1 - desired and unpressed == (before if desired != original else target),
                            "row changed before recovery")
                    recovered.append(unpressed)
                    return driver_click(window, resolve)

                driver_click = driver.click
                with patch.object(driver, "click", side_effect=recover):
                    driver.drive_toggle(name, driver.own, element, desired, check)
            else:
                driver.press(element, driver.own)
        else:
            require(path == "AXValue", "unknown toggle route")
            if not caps["settable"]:
                it.tried = True
                raise Unavailable("Logic does not let AXValue of this control be set")
            driver.at(driver.own)
            driver.write(element(), "Value", bool(desired))
        time.sleep(.65)

    dispatch(1 - original)
    it.tried = True
    seen = observe()
    require(seen == target and read_value() == 1 - original, f"read {seen}, wanted {target}")
    if name == "track_focus":
        initial, = before["selected"]
        driver.drive_toggle(name, driver.own, lambda: element_for_focus(it, stamp, initial, refs), 1)
        time.sleep(.5)
    else:
        dispatch(original)
    require(observe() == before and read_value() == original, "restoration failed")
    if recovered:
        it.note(**stamp, control=name, path=path, swallowed=True, recovered=True,
                before=before, expected=target, observed=seen, restored=observe())
        with (it.out / "evidence.jsonl").open("a") as log:
            print(json.dumps(dict(stamp, control=name, path=path, verified=False, swallowed=True,
                                  before=recovered[0], observed=recovered[0], recovered_by="coordinate_click",
                                  restored=before, reason="AXPress had no effect"), ensure_ascii=False), file=log)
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
        it.tried = True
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


def restrict_channel(it, path):
    from unittest.mock import patch
    stop_server(it)
    allowed = [name for name, channels in ui.swift_tables()[0].items() if path not in channels]
    with patch.dict(os.environ, LOGIC_MCP_DEBUG_ONLY_CHANNEL=path,
                    LOGIC_MCP_DEBUG_ONLY_CHANNEL_PASS=",".join(allowed)):
        if path == "OSC":
            from probe_299 import start_surface
            with patch.dict(os.environ, LOGIC_MCP_OSC_SURFACE="1"):
                start_surface(it)
        else:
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
    recipes = read_table()["recipes"]
    views = {"score": "view.toggle_score_editor", "step_editor": "view.toggle_step_editor",
             "automation": "view.toggle_automation"}
    cases = [(views[r["case"]], r) for r in recipes if r["op"] == "navigate.toggle_view"
             and views.get(r.get("case")) in todo]
    return cases + [(keys[r["op"]], r) for r in recipes
            if "case" not in r and r["op"] in keys and r["read"] in READINGS
            and r["op"] not in {"edit.cut", "edit.paste", "edit.bounce_in_place", "midi.import_file",
                                "tracks.record_sequence", "tracks.sort_verified"}
            and r["expect"].keys() & EXPECTATIONS and r["expect"].get("differs") is not False
            and not r.get("apart")]


def target_matches(read, params, observed):
    if read == "send0_level":
        match = re.fullmatch(r"\s*([+-]?\d+(?:\.\d+)?)\s*(?:dB)?\s*", str(observed).replace("−", "-"))
        return bool(match and float(match[1]) == float(params["level_db"]))
    if read == "chords":
        if len(observed) != 1:
            return False
        row, = observed
        def spoken(note):
            return re.sub(r"^([A-G])b$", r"\1 flat", note.replace("#", " sharp"))
        title = spoken(params["root"]) + " " + params["quality"]
        if params.get("bass"):
            title += "/" + spoken(params["bass"])
        if len(row) == 3:
            return (row[0] == params["bar"] and row[1] == params.get("beat", 1)
                    and row[2].casefold() == title.casefold())
        return params.get("beat", 1) == 1 and tuple(row) == (title, params["bar"])
    return False


def verified_change(expect, before, after):
    independent = {key: value for key, value in expect.items() if key in EXPECTATIONS}
    if isinstance(after, list) and any("chord group" in str(x).lower() or "코드 그룹" in str(x) for x in after):
        return False
    return (bool(independent.keys() - {"differs"}) and before is not None and after is not None and before != after
            and not unmet(independent, before, after, {}))


class AtlasLive(Live):
    def recipe_call(self, op, params):
        if op == getattr(self, "trial_operation", None) and self.timing.phase == "call":
            self.tried = True
            reply, refused = super().recipe_call(op, params)
            self.trial_reply = self.trial_reply or reply
            return reply, refused
        return super().recipe_call(op, params)

    def read_send0_level(self):
        tracks = self.read_tracks()
        require(tracks[0] == self.names["track0"] and tracks.count(tracks[0]) == 1, "send owner changed")
        levels = self.read_strip(0, "levels")
        require(len(levels) == len(self.read_strip(0, "sends")) == 1, "ambiguous send")
        return level_db(levels[0])


def recipe_verified(recipe, expected, before, after):
    read = recipe["read"]
    if before is None or after is None or before == after:
        return False
    if read == "send0_level":
        return target_matches(read, recipe["params"], after) and not target_matches(read, recipe["params"], before)
    if read == "chords":
        old, new = Counter(map(tuple, before)), Counter(map(tuple, after))
        return not old - new and target_matches(read, recipe["params"], list((new - old).elements()))
    if read == "zoom" and recipe["op"] == "navigate.set_zoom":
        return min(before, after) > 0      # a level names no width: that it moved is all there is to see
    if read in ("mixer_visible", "score_visible", "step_editor_visible", "automation_visible"):
        return isinstance(before, bool) and after is (not before)
    return verified_change(expected, before, after)


def part_arg(value):
    match = re.fullmatch(r"([1-9]\d*)/([1-9]\d*)", value)
    if not match or int(match[1]) > int(match[2]):
        raise argparse.ArgumentTypeError("expected i/n with 1 <= i <= n")
    return int(match[1]), int(match[2])


def partition(keys, part):
    i, n = part
    return sorted(keys)[i - 1::n]


def isolate(it, point, action, report):
    try:
        action()
        return True
    except TimeoutError:
        raise
    except Exception as exc:
        report(point, False, diagnostic(it, exc))
        return False


def retained_readings(previous, current):
    changed = set(worklist(previous, current))
    return {key: True for key, passed in (previous or {}).get("readOutcomes", {}).items()
            if passed is True and key in current["controls"] and key not in changed}


def observe_control(it, key, hits, report, pressed):
    readings = Counter((h["role"], tuple(h["actions"] or ()), h["settable"],
                        tuple(h["status"])) for h in hits)
    it.note(census=key, hits=hits)
    good = bool(hits) and not any(capability_unknown(h, pressed) for h in hits)
    it.atlas_snapshot["readOutcomes"][key] = good
    report("read/" + key, good, str(dict(readings)) if hits else "not exposed in fixture")


def select_first_track(it):
    names = it.read_tracks()
    require(names and names[0] and names.count(names[0]) == 1, "first strip ambiguous")
    initial, = it.read_tracks_selected()
    if initial != 0:
        owned(it)
        it.call("tracks.select", {"index": 0})
    selected = it.settle("tracks_selected", lambda value: value == [0])
    it.note(first_strip=names[0], initial=initial, selected=selected)
    require(selected == [0] and it.read_tracks() == names, "first strip selection not confirmed")


def reversible(it, stamp, key, path, spec, recipe, report):
    """One disposable project per attempt. Never replay a command solely on an AX capability."""
    point = key + "/" + path
    reopen_fixture(it)
    owned(it)
    require(not it.overlays(), "unexpected overlay before attempt")
    it.note(attempt=point, window=it.window_evidence())
    locale = stamp["locale"]
    if (key in ("eq_bypass", "mixer_mute", "chromaverb_room_type")
            or spec.get("role") == "AXSlider" and key != "sampler_release"):
        select_first_track(it)
    if key in ("track_focus", "track_mute", "cycle", "eq_bypass", "mixer_mute"):
        driver = native_driver(it, locale)
        try:
            if key == "track_focus" and path == "coordinate_click":
                guard_trials(it, driver, stamp, report)
            if key in ("track_focus", "track_mute"):
                header_trial(it, driver, stamp, key, path)
            else:
                test_toggle(it, driver, stamp, key, path)
        finally:
            driver.ax.close()
    elif key in ("view.toggle_mixer", "view.toggle_inspector"):
        product_pane(it, stamp, key.split("_")[-1])
    elif key in ("track.set_instrument", "sampler_release"):
        def trial(name, route, action):
            if name == key and route == path:
                action()
        sampler_fixture(it, stamp, trial)
    elif key == "chromaverb_room_type":
        room_trial(it, stamp, key, spec)
    elif spec.get("role") == "AXSlider":
        slider_trial(it, stamp, key, spec)
    elif key in ("transport.toggle_cycle", "track.set_mute"):
        restrict_channel(it, path)
        offset = (it.out / "server.stderr").stat().st_size
        try:
            (product_cycle if key == "transport.toggle_cycle" else product_mute)(it, stamp, path)
        finally:
            it.tried = witnessed(it, offset, key, path)
            it.unwitnessed = not it.tried
        require(it.tried, "channel restriction not confirmed")
    else:
        require(recipe is not None, "no reversible recipe")
        forced = path if len(ui.flows(locale)[key]["preferred"]) > 1 else None
        if forced:
            restrict_channel(it, forced)
        run_recipe(it, stamp, key, recipe, path, forced)
        if recipe["op"] in NO_PROJECT and it.read_document_count() == 0:
            # These rows end with the refusal without a project, after the change was read and taken back.
            it.atlas_snapshot["outcomes"][key][path] = True
            return
    owned(it)
    require(not it.overlays(), "unrestored overlay")
    it.atlas_snapshot["outcomes"][key][path] = True


def run_recipe(it, stamp, control, recipe, path, forced):
    it.names["copy"] = str(it.copy)
    it.learn()
    it.names["region_count"] = len(it.regions())
    original = it.overlays()
    require(not original, "unexpected overlay before recipe")
    try:
        offset = (it.out / "server.stderr").stat().st_size
        it.trial_operation, it.trial_reply = recipe["op"], None
        try:
            with recipe_context(it, recipe["op"]):
                wrong, lost, before, after = it.row(recipe, read_table()["states"])
        finally:
            if forced and it.tried:
                it.unwitnessed = not witnessed(it, offset, control, forced)
        require(not it.unwitnessed, "channel restriction not confirmed")
        reply = it.trial_reply or {}
        if forced and reply.get("state") == "C" and reply.get("write_attempted") is False:
            it.tried = False
            raise Unavailable("The server refused before it wrote: " + str(reply.get("hint") or reply.get("error")))
        expected = fill(recipe["expect"], it.names)
        if (forced == "OSC" and reply.get("observed_track_selection") and wrong == ["tracks_selected moved too"]
                and lost == ["tracks_selected not restored"]):
            # The surface can only address the selected strip. The reply says so; the insert itself was read back both ways.
            wrong, lost = [], []
        if forced == "CGEvent" and set(wrong) <= {"refused", "state B"}:
            # A key press cannot read its own result, so the server answers B by design. The reading here is independent of it.
            wrong = []
        verified = recipe_verified(recipe, expected, before, after) and not wrong and not lost
        entry = dict(stamp, control=control, path=path, verified=verified, before=before,
                     observed=after, read=recipe["read"], expected=expected,
                     requested=recipe.get("params", {}), wrong=wrong, lost=lost)
        with (it.out / "evidence.jsonl").open("a") as log:
            print(json.dumps(entry, ensure_ascii=False, default=str), file=log)
        require(verified, f"{recipe['read']} {before!s:.100} -> {after!s:.100} {wrong} {lost}")
    finally:
        it.cleanup(original)
        it.pinned_document = str(it.copy)


def guard_trials(it, driver, stamp, report):
    import objc
    locale = stamp["locale"]
    zoom = it.get(it.arrange_control("AXSlider", "verticalZoomSlider"), "AXValue")
    require(zoom is not None, "zoom unreadable")
    try:
        it.vertical_zoom(1.0)
        radios = [focus_radio(it, locale, i) for i in range(len(it.headers()))]
        clipped = [r for r in radios if it.ax.frame(r) and not ui.inside(rect(it, r), rect(it, owned(it)))]
        blocked = bool(clipped) and refusal(driver, objc.pyobjc_id(clipped[0]))
        report("offscreen-refusal", blocked, f"{len(clipped)} clipped, no event" if blocked
               else "missing clipped target or event posted")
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
        blocked = refusal(driver, target, objc.pyobjc_id(foreign))
        report("wrong-hit-refusal", blocked, "no event" if blocked else "foreign target received event")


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
    # On 13.0.1 the switch shows the zoom ("100%"), and an Editor drawn as one picture has no slider of its own.
    zoom = any(isinstance(text, str) and re.fullmatch(r"\d+\s?%", text) for text in (value, title))
    if not tables and not rows and (described or zoom) and "Controls" not in names:
        return "Editor"
    raise RuntimeError(f"unknown editor view value={value!r} title={title!r} tables={tables} rows={rows} sliders={described}")


@contextmanager
def controls_view(it, window, spec=None, locale=None):
    if spec is not None and shows(it, window, spec, locale):
        yield
        return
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
def editor(it, plugin, spec=None, locale=None):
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
        # A help tag under the pointer is listed among the windows too.
        opened, = [w for w in it.get(it.app(), "AXWindows") if w not in baseline and it.get(w, "AXRole") == "AXWindow"
                   and not it.get(w, "AXModal") and not it.get(w, "AXDocument")]
        require(any(it.get(e, "AXValue") == plugin for e, _ in it.ax.walk(opened, 5)
                    if it.get(e, "AXRole") == "AXStaticText"), "unexpected editor")
        with controls_view(it, opened, spec, locale):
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


def shows(it, window, spec, locale):
    """The view that is open already names this control, so nothing has to be switched."""
    named = [e for e, _ in it.ax.walk(window, 12) if it.get(e, "AXRole") == spec["role"]
             and it.get(e, "AXDescription") == spec.get("description", spec.get("label"))]
    return bool(named) and (len(named) == 1 or twice_shown(it, named)) and not spec.get("description_regex")


def twice_shown(it, found):
    """Channel EQ draws its master Gain twice in the Editor. The same value and display on both is one parameter."""
    return len({(it.get(e, "AXValue"), it.get(e, "AXValueDescription")) for e in found}) == 1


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
            labels = [(it.get(e, "AXValue") or "").strip(" \xa0:：") for e in cells
                      if it.get(e, "AXRole") == "AXStaticText"]
            match = (ui.release_keys(labels, locale) if spec.get("description_regex")
                     else spec.get("description", spec.get("label", "")).rstrip(":") in labels)
            if match:
                found.extend(e for e in cells if it.get(e, "AXRole") == spec["role"])
    if len(found) > 1 and spec["role"] == "AXSlider":
        # A Controls row exposes its slider twice: the control with a display string and a mirror
        # with the same value and none. Only that exact shape names one target.
        shown = [e for e in found if it.get(e, "AXValueDescription")]
        if len(shown) == 1 and len({it.get(e, "AXValue") for e in found}) == 1:
            found = shown
        elif twice_shown(it, found):
            found = found[-1:]      # the one the song tools take
    if len(found) != 1:
        candidates = [describe(it, e) for e, _ in it.ax.walk(window, 12)
                      if it.get(e, "AXRole") in (spec["role"], "AXStaticText")]
        it.note(parameter=spec, candidates=candidates, matches=len(found))
        raise RuntimeError(f"{spec} matched {len(found)}; observed {candidates[:4]}")
    return found[0]


def room_trial(it, stamp, key, spec):
    with it.mixer_for_read(), editor(it, spec["scope"], spec, stamp["locale"]) as window:
        def resolve():
            return parameter(it, window, spec, stamp["locale"])
        def select(value):
            owned(it)
            popup = resolve()
            caps = capabilities(it, popup)
            require("AXPress" in (caps["actions"] or []) and caps["settable"] is not None, "popup flags")
            before = it.get(popup, "AXValue")
            require(before and before != value, "no room change")
            it.tried = True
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
    with it.mixer_for_read(), (nullcontext(first_strip(it)) if key == "mixer_fader" else editor(it, spec["scope"], spec, stamp["locale"])) as window:
        def resolve():
            return parameter(it, window, spec, stamp["locale"])

        element = resolve()
        caps = capabilities(it, element)
        it.note(control=key, target=describe(it, element), capabilities=caps)
        require(caps["settable"] and caps["actions"] is not None, "no writable AXValue")
        raw, lo, hi, display = [it.get(element, "AX" + k) for k in ("Value", "MinValue", "MaxValue", "ValueDescription")]
        require(display and lo <= raw <= hi and lo < hi, "no slider range or display")
        step = (hi - lo) / 50 if hi - lo <= 2 else 1
        step = step if raw + 5 * step <= hi else -step
        require(lo <= raw + 5 * step <= hi, "unsafe step")
        def value():
            return it.get(resolve(), "AXValue")
        # One step of a long scale can stay below what the display rounds to (ChromaVerb's Decay): go on until it shows.
        for n in range(1, 6):
            wanted = raw + n * step
            require(attempt(it, stamp, key, "AXValue", resolve, wanted, value) == wanted, "slider missed requested target")
            changed = it.get(resolve(), "AXValueDescription")
            if changed != display:
                break
        require(attempt(it, stamp, key, "AXValue", resolve, raw, value) == raw
                and it.get(resolve(), "AXValueDescription") == display, "slider restore failed")
        require(changed and changed != display, "display did not change")


def reopen_fixture(it):
    # One lost window must not fail every later row: close_own proves the full document
    # inventory is only our copy before it closes anything, and the reopened fixture is
    # checked by owned() below.
    try:
        owned(it)
        readable = True
    except RuntimeError:
        readable = False
    if readable:
        if it.overlays():
            it.cleanup([])
            it.pinned_document = str(it.copy)
            owned(it)
        require(not it.overlays(), "cannot reset fixture under an overlay")
    stop_server(it)
    it.close_own()
    require(it.osa("get count of documents") == "0", "fixture did not close")
    require(it.copy == it.out / "Atlas.logicx" and not it.copy.is_symlink(), "not our fixture")
    shutil.rmtree(it.copy)
    shutil.copytree(FIXTURE, it.copy)
    it.pinned_document = str(it.copy)
    subprocess.run(["open", "-b", it.L.LOGIC_BUNDLE, str(it.copy)], check=True, timeout=25)
    it.bring(it.L.LOGIC_BUNDLE)
    it.ready()
    owned(it)
    it.start()


def sampler_fixture(it, stamp, trial):
    from Scripts.score_rebuild.exchange import patch
    before = it.read_tracks()
    # Logic names the new track after its patch. An older track with that name would make set_instrument refuse both.
    if before.count("Deluxe Classic") == 1:
        owned(it)
        it.call("tracks.rename", dict(index=before.index("Deluxe Classic"), name="Atlas Keys"))
        before = it.settle("tracks", lambda value: "Atlas Keys" in value)
    prior_headers, prior_selected = it.headers(), it.read_tracks_selected()
    require(before and all(before) and patch not in before, "ambiguous instrument baseline")
    owned(it)
    it.call("tracks.create_instrument")
    names = it.settle("tracks", lambda value: len(value) == len(before) + 1)
    selected = it.read_tracks_selected()
    headers = it.headers()
    it.note(control="sampler-fixture", before=before, after=names, selected=selected,
            new_headers=[i for i, h in enumerate(headers) if h not in prior_headers])
    index = new_track(before, names, selected, prior_headers, headers, prior_selected)
    owned(it)
    it.tried = it.trial_control == "track.set_instrument"
    it.call("tracks.set_instrument", dict(index=index, expected_name=names[index], category="Bass", preset=patch))
    expected = names[:index] + [patch] + names[index + 1:]
    observed = it.settle("tracks", lambda value: value == expected)
    require(observed == expected and it.read_tracks_selected() == [index], "patch not on the selected track")
    trial("track.set_instrument", "Accessibility",
          lambda: record(it, stamp, "track.set_instrument", "Accessibility", names, expected, observed))
    it.sampler_track = patch
    spec = ui.find("sampler_release", stamp["locale"])
    trial("sampler_release", "AXValue", lambda: slider_trial(it, stamp, "sampler_release", spec))


PATCH_HOST = ui.DECLARED
LEGACY = ("Version 5", "Any Material", "Monophonic", "Pads", "Rhythmic", "Beats Only")


def unexpected_changes(logic, changes):
    # Keep the raw comparison in records.jsonl. Only these exact transitions
    # are accounted for by the installed patch's tables.
    # A no-break space or a capital makes no other label: the index of the declared Logic cannot tell them apart.
    def spaced(labels):
        return {k: sorted({v.replace("\xa0", " ").casefold() for v in vs}) for k, vs in labels.items()}
    remaining = {k: c for k, c in changes.items() if not (isinstance(c.get("expected"), dict) and isinstance(c.get("observed"), dict)
                                                          and spaced(c["expected"]) == spaced(c["observed"]))}
    if logic == PATCH_HOST:
        icon = "globalMenuItemCall:Track/Assign Track Icon…:1"
        keys = [["Localizable.strings", key] for key in ("Assign Track Icon…", "Assign Track Icon…#DMD")]
        if remaining.get(icon) == dict(expected=keys, observed=keys[1:]):
            del remaining[icon]
        control = "pluginWindowControlsViewMenuItem"
        delta = remaining.get(control, {})
        previous = delta.get("expected", {})
        if previous.get("zh-TW") == ["控制"] and delta.get("observed") == {**previous, "zh-TW": ["控制項目"]}:
            del remaining[control]
    return remaining


def predict(commands, locale, logic=None):
    result = []
    for c in commands:
        parent = tuple(c["ancestry"][locale])
        action = c["id"].split(":")[0] + ":"
        result.append((action, parent, c["labels"][locale], c["conditional"]))
        if logic == PATCH_HOST and c["id"] == "localMenuItemAction:Edit/Time Stretch/Time Stretching Algorithm/Percussive:1":
            labels = ui._strings(locale)
            result.extend((action, parent + (labels["Legacy Algorithms"],), labels[name], True) for name in LEGACY)
    return result


def menu_sequence(tree):
    result = []
    for path, node in tree.items():
        title = node.get("Title")
        if not path.startswith("menus/") or node.get("Identifier") not in ui.DISPATCHERS or not title or not title.strip():
            continue
        parts = path.split("/")
        parents = [tree["/".join(parts[:i])] for i in range(2, len(parts))]
        ancestry = tuple(p["Title"].replace("\xa0", " ") for p in parents
                         if p["Role"] in ("AXMenuItem", "AXMenuBarItem") and p.get("Title"))
        result.append((node["Identifier"], ancestry, title.replace("\xa0", " ")))
    return result


def check_commands(expected, observed):
    parents = {item[1] for item in observed}
    required = [entry[:3] for entry in expected if not entry[3] or entry[1] in parents]
    actual = [entry[:3] for entry in observed]
    if actual != required:
        index = next((i for i, pair in enumerate(zip(actual, required)) if pair[0] != pair[1]),
                     min(len(actual), len(required)))
        raise RuntimeError(f"dispatcher {index}: saw {actual[index:index+1]}, wanted {required[index:index+1]}")


def layout(it, locale):
    compare = ui.locale_tools()
    def node(element, depth=0):
        role = it.get(element, "AXRole")
        require(role and depth < 80, f"unknown layout at depth {depth}")
        result = dict(Role=role, Identifier=it.get(element, "AXIdentifier"))
        if role in ("AXMenuBarItem", "AXMenuItem"):
            result["Title"] = it.get(element, "AXTitle")
        if role in ("AXWindow", "AXGroup", "AXToolbar"):
            frame = it.ax.frame(element)
            result.update(w=frame[2] if frame else None, Description=it.get(element, "AXDescription"),
                          RoleDescription=it.get(element, "AXRoleDescription"))
        result["c"] = [node(child, depth + 1) for child in it.ax.children(element)]
        return result
    return compare.flatten(dict(lang=locale, window=node(owned(it)), menus=node(it.get(it.app(), "AXMenuBar"))))


def widths(it, locale, wide):
    import objc
    from Foundation import NSBundle
    functions = {}
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), functions,
                             [("AXValueCreate", b"@In^{CGSize=dd}")])
    window = owned(it)
    frame = it.ax.frame(window)
    original = it.get(window, "AXSize")
    status, writable = it.ax.f["AXUIElementIsAttributeSettable"](window, "AXSize", None)
    require(original and frame and status == 0 and writable, "window size not writable")
    small = functions["AXValueCreate"](2, (frame[2] * .7, frame[3]))
    require(small, "cannot encode narrow size")
    try:
        require(it.ax.set(window, "AXSize", small) == 0, "resize refused")
        time.sleep(.5)
        narrow = layout(it, locale)
        folds = ui.locale_tools().folding(wide, narrow)
        forms = {path: dict(description=f[1], wide=f[2], narrow=f[3],
                            widths=[wide[path]["w"], narrow[path]["w"]]) for path, f in folds.items()}
        for path, form in forms.items():
            form["members"] = sorted({node["Identifier"] for tree in (wide, narrow)
                                      for k, node in tree.items() if k.startswith(path + "/") and node.get("Identifier")})
        it.note(widths=[wide["window"]["w"], narrow["window"]["w"]], folds=forms)
        return forms
    finally:
        require(owned(it) == window, "window changed while narrow")
        it.ax.set(window, "AXSize", original)
        time.sleep(.5)
        require(it.ax.frame(window) == frame, "size not restored")


def measure(it, previous, report, deadline, part, only=()):
    import objc
    from Foundation import NSBundle
    objc.loadBundleFunctions(NSBundle.bundleWithPath_(it.L.HISERVICES), it.ax.f, [
        ("AXUIElementCopyActionNames", b"i@o^@"), ("AXUIElementIsAttributeSettable", b"i@@o^Z"),
        ("AXUIElementGetPid", b"i@o^i"),
        ("AXUIElementCreateSystemWide", b"@"), ("AXUIElementCopyElementAtPosition", b"i@ffo^@")])
    locale = it.locale()
    app = it.AppKit.NSRunningApplication.runningApplicationWithProcessIdentifier_(it.L.logic_pid())
    from Scripts.logic_canon import app_build
    require(app and app.bundleIdentifier() == it.L.LOGIC_BUNDLE, "unknown Logic process")
    url = app.bundleURL()
    bundle = NSBundle.bundleWithURL_(url)
    logic = app_build(url.path())
    running = dict(app=logic["app"], version=it.read_logic_version(),
                   build=str(bundle.objectForInfoDictionaryKey_("CFBundleVersion")))
    it.note(pid=app.processIdentifier(), bundle=url.path(), bundle_id=app.bundleIdentifier(),
            plist=logic, running=running, declared=ui.LOGIC, locale=locale, window=it.window_evidence())
    require(running == logic, f"bundle changed during inspection {running} vs {logic}")
    if logic != ui.LOGIC:
        def compare():
            observed = ui.compare_bundle(str(url.path()), ui.registry())
            it.note(resource_comparison=observed)
            changed = sorted(unexpected_changes(logic, observed["changes"]))
            report("resource-comparison", not changed and observed["keyCount"] == ui.registry()["resources"]["keyCount"],
                   f"{observed['keyCount']} keys, {len(observed['changes'])} differences, {len(changed)} unexpected {changed[:10]}")
        isolate(it, "resource-comparison", compare, report)
    inspect_fixture(it, previous, report, deadline, part, locale, logic, only)


def supported_host(logic):
    return (logic.get("app") == "Logic Pro" and uses_logic13_behavior(logic.get("version"))
            and isinstance(logic.get("build"), str) and re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", logic["build"]) is not None)


def inspect_fixture(it, previous, report, deadline, part, locale, logic, only=()):
    registry = ui.registry()
    require(locale in registry["resources"]["locales"], f"unknown locale {locale}")
    qualified = supported_host(logic)
    window = it.window_evidence()
    report("host", qualified, f"seen={logic} locale={locale} AX={window}")
    reference = previous
    if previous and previous.get("logic") != logic:
        previous = None  # never transfer a successful path across builds
    prediction = predict(registry["commands"], locale, logic)
    it.note(prediction=prediction)
    wide, folds = {}, {}
    if isolate(it, "layout", lambda: wide.update(layout(it, locale)), report):
        actual = menu_sequence(wide)
        it.note(observed_commands=actual)
        if isolate(it, "dispatcher", lambda: check_commands(prediction, actual), report):
            report("dispatcher", True, f"{len(actual)} commands in predicted order")
        if qualified and isolate(it, "width", lambda: folds.update(widths(it, locale, wide)), report):
            report("width", True, f"{len(folds)} changed groups")
    stamp = dict(logic=logic, locale=locale, date=datetime.now(timezone.utc).isoformat())
    owned(it)
    nodes, controls = crawl(it, locale)
    atlas, rows = census_selectors(locale)
    definitions = {k: fingerprint(v) for k, v in {**atlas, **rows}.items()}
    deps = {k: [*r["find"].get("controls", []), *r["find"].get("selectors", [])]
            + ([r["find"]["policy"]] if "policy" in r["find"] else []) for k, r in rows.items()}
    commands = {c["id"]: c for c in registry["commands"]}
    for key, action in registry["actions"].items():
        members = [registry["controls"][m] for m in action["controls"]]
        affected = related_folds(folds, action["controls"])
        definitions[key] = fingerprint([definitions[key], members, [commands[c] for c in action["commands"]],
                                        [(p, folds[p]["wide"], folds[p]["narrow"]) for p in affected]])
    for file, bindings in ui.registry()["bindings"].items():
        if not file.startswith("Scripts/"):
            continue
        for site, actions in bindings.items():
            if "ui_flows.label(" in site:
                for action in actions:
                    definitions[action] = fingerprint([definitions[action], site])
    current = dict(stamp, folds=folds, nodes=nodes, controls=controls, definitions=definitions, dependencies=deps)
    if reference and reference.get("locale") == locale:
        current["changed"] = worklist(reference, current)
        it.note(compared_to=reference.get("logic"), changed=current["changed"])
    todo = pending(previous, current, rows)
    outcomes = {k: {p: True for p, ok in group.items() if ok is True and p not in todo.get(k, [])}
                for k, group in (previous or {}).get("outcomes", {}).items() if k in rows}
    for k, paths in todo.items():
        outcomes.setdefault(k, {}).update(dict.fromkeys(paths, False))
    current["outcomes"] = outcomes
    current["readOutcomes"] = retained_readings(previous, current)
    current["evidence"] = [s for s in (previous or {}).get("evidence", [])
                           if s.get("verified") is True and s.get("logic") == logic and s.get("locale") == locale
                           and outcomes.get(s["control"], {}).get(s["path"]) is True]
    it.atlas_snapshot, it.required = current, {}
    current["reasons"] = {}
    report("windows-menus-inspector", all(controls[k] for k in (
        "track_focus", "bounce_project", "mixer_fader", "controlBar/inspectorButton")), f"{len(nodes)} nodes")
    pressed = press_roles(rows)
    unknown = Counter((c["role"], tuple(c["status"])) for c in nodes
                      if c["matches"] and capability_unknown(c, pressed))
    report("capabilities", not unknown, str(unknown) if unknown else "all matched nodes readable")
    errors = [n["error"] for n in nodes if "error" in n]
    if errors:
        report("incomplete-census", False, f"{len(errors)} unavailable subtrees: {errors[:3]}")
    require(set(only) <= rows.keys(), "unknown control")
    selected = set(only) or set(partition(rows, part))
    todo = {k: v for k, v in todo.items() if k in selected}
    it.required = todo if qualified and locale in ui.LOCALES else {}
    (it.out / "remeasure.json").write_text(json.dumps(todo, indent=2))
    standalone = registry["controls"].keys() - rows.keys()
    facts = selected | (set() if only else set(partition(standalone, part)))
    for key in sorted(facts - current["readOutcomes"].keys()):
        isolate(it, "read/" + key, lambda: observe_control(it, key, controls[key], report, pressed), report)
    if not qualified or locale not in ui.LOCALES:
        report("actions", False, f"{logic} {locale} census only, no writes")
        return
    recipes = dict(trials(rows, todo))
    # Establish all exclusions before the first live attempt. A slow editor
    # must not hide why an unrelated action could never run on this fixture.
    runnable = []
    for key, paths in todo.items():
        spec = rows[key]["find"]
        for path in paths:
            point = key + "/" + path
            if not can_reverse(key, path, spec, recipes):
                reason = why_not(key, path, spec)
                current["reasons"][point] = reason
                report(point, False, reason)
            else:
                runnable.append((key, path, spec))
    # Try competing paths together before spending the remaining time on single routes.
    runnable.sort(key=lambda entry: len(rows[entry[0]]["preferred"]) == 1)
    for key, path, spec in runnable:
        point = key + "/" + path
        it.tried, it.unwitnessed = False, False
        it.trial_control, it.trial_operation = key, None
        if time.monotonic() >= deadline:
            current["reasons"][point] = "Fixture time limit reached before trial"
            report(point, False, current["reasons"][point])
            continue
        try:
            reversible(it, stamp, key, path, spec, recipes.get(key), report)
        except Exception as exc:
            # Keep raw diagnostics (including paths and window titles) in the local log only.
            stage = "Trial did not verify" if it.tried else "Fixture preparation or control lookup failed"
            frame = traceback.extract_tb(exc.__traceback__)[-1]
            current["reasons"][point] = f"{stage} ({frame.name}, {type(exc).__name__})"
            if it.unwitnessed:
                current["reasons"][point] = "No debug witness for the requested channel"
                current.setdefault("unwitnessed", []).append(point)
            elif it.tried:
                current.setdefault("attempted", []).append(point)
            if isinstance(exc, Unavailable):
                current["reasons"][point] = str(exc)
            elif " was refused: " in str(exc):
                current["reasons"][point] = "The server refused before it wrote: " + str(exc).split(" was refused: ", 1)[1]
            if isinstance(exc, TimeoutError):
                raise
            report(point, False, diagnostic(it, exc))


LOGIC13_NO_MCU = ("track.select", "track.set_mute", "track.set_solo", "track.set_arm")


def why_not(key, path, spec):
    """Why the map has no trial of this route, in words for its reader."""
    if path == "MCU" and key in LOGIC13_NO_MCU:
        return "The server does not use MCU here on Logic 13: the selection lives in the Mixer, and MCU confirms nothing"
    if "operation" not in spec:
        return "A step of the song tools that opens a dialog, writes a file or edits what they made; not pressed on this project"
    rows = [r for r in read_table()["recipes"] if r["op"] == spec["operation"]]
    recipe = next((r for r in rows if "case" not in r), None)
    if rows and recipe is None:
        return "The recipe table checks this command in special cases only, not one way of sending it by itself"
    if recipe is None:
        return "The recipe table has no row that makes this change, reads it and takes it back"
    if not recipe.get("undo"):
        return "Leaves nothing in the project to compare before and after; its own row in the recipe table checks the answer"
    return "Needs more than this project has (files, recording, playback, another window); its own row in the recipe table checks it"


def can_reverse(key, path, spec, recipes):
    if path == "MCU" and key in LOGIC13_NO_MCU:
        return False
    if key in ("track_focus", "track_mute", "cycle", "eq_bypass", "mixer_mute",
               "transport.toggle_cycle", "track.set_mute"):
        return True
    if key in ("view.toggle_mixer", "view.toggle_inspector", "track.set_instrument"):
        return path == "Accessibility"
    if key == "chromaverb_room_type":
        return path == "AXPress"
    if spec.get("role") == "AXSlider":
        return path == "AXValue"
    return key in recipes and (bool(recipes[key].get("undo")) or key == "edit.undo")


def finish(it, results, report):
    snapshot = getattr(it, "atlas_snapshot", None)
    if not snapshot:
        return
    outcomes = snapshot["outcomes"]
    evidence = it.out / "evidence.jsonl"
    samples = [json.loads(line) for line in evidence.read_text().splitlines()] if evidence.exists() else []
    qualified = supported_host(snapshot.get("logic", {})) and snapshot["locale"] in ui.LOCALES
    if qualified:
        for sample in samples:
            if (sample.get("locale") != snapshot["locale"] or sample.get("logic") != snapshot["logic"]
                    or sample["path"] not in it.required.get(sample["control"], [])):
                raise ValueError("unexpected route in trial log")
    for key, paths in it.required.items():
        for path in paths:
            point = key + "/" + path
            attempts = [s for s in samples if (s["control"], s["path"]) == (key, path)]
            success = bool(attempts) and all(s["verified"] is True for s in attempts)
            success = success and results.get("cleanup", False) and results.get(point, outcomes[key][path])
            if path == "coordinate_click" and key == "track_focus":
                success = success and results.get("offscreen-refusal", False) and results.get("wrong-hit-refusal", False)
            outcomes[key][path] = success
            reason = snapshot.get("reasons", {}).get(point, "Probe stopped before trial")
            if point in snapshot.get("unwitnessed", []):
                for sample in attempts:
                    sample.update(verified=False, attempted=False, reason=reason)
            if not success and attempts:
                reason = ("Fixture cleanup failed" if not results.get("cleanup") else
                          snapshot.get("reasons", {}).get(point, "Readback, restoration or route witness failed"))
                if all(a["verified"] is True for a in attempts):
                    attempts[-1].update(verified=False, reason=reason)
                for sample in attempts:
                    if sample["verified"] is False:
                        sample.setdefault("reason", reason)
            elif not attempts and qualified:
                samples.append(dict(logic=snapshot["logic"], locale=snapshot["locale"], date=snapshot["date"],
                                    control=key, path=path, verified=False, reason=reason,
                                    attempted=point in snapshot.get("attempted", [])))
            if point not in results:
                report(point, success, f"observed {attempts[-1]['observed']!s:.180}" if success else reason)
    if qualified:
        measured = ui.load()
        retained = snapshot.get("evidence", [])
        ui.apply_evidence(measured, retained + samples, host=snapshot["logic"])
        snapshot["evidence"] = retained + samples
        forms = snapshot.get("folds", {})
        for action in measured["actions"].values():
            action["foldedForms"] = [forms[k] for k in related_folds(forms, action["controls"])]
        (it.out / "ui-flows.json").write_text(ui.compact(ui.packed(measured)) + "\n")
    temp = it.out / "atlas.tmp"
    temp.write_text(json.dumps(snapshot, ensure_ascii=False))
    temp.replace(it.out / "atlas.json")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--previous", type=Path)
    parser.add_argument("--part", type=part_arg, default=(1, 1), help="stable control partition i/n, starting at 1")
    parser.add_argument("--only", nargs="+", default=(), metavar="CONTROL", help="only these entries of the map")
    args = parser.parse_args()
    results = {}

    def report(point, passed, detail=""):
        results[point] = bool(passed)
        print(("PASS " if passed else "FAIL ") + point + ("" if not detail else " " + " ".join(str(detail).split())),
              flush=True)

    def stop(*_):
        raise TimeoutError("probe interrupted")

    it = None
    opened = copied = False
    for sig in (signal.SIGALRM, signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, stop)
    deadline = time.monotonic() + 470
    signal.alarm(485)  # reserve 105 seconds for cleanup and 10 for publication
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
        measure(it, previous, report, deadline, args.part, args.only)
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
