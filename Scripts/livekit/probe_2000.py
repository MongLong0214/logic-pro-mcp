#!/usr/bin/env python3
"""Verify patch loads and reactivation of a retained row on another track."""
from concurrent.futures import ThreadPoolExecutor
import time
import re
from pathlib import Path

from probe_2001 import run


def phases(log, total):
    result = []
    previous = 0
    for ms, phase in re.findall(r"patch_browser ms=(\d+) (\w+)", log):
        result.append((phase, (int(ms) - previous) / 1000))
        previous = int(ms)
    return result + [("reply", round(total - previous / 1000, 3))]


def retained_load(before, after, readings, reply):
    index = before["strip"]
    wanted = before["settings"].copy()
    wanted[index] = "Vintage Upright"
    return (before["rows"] == ["Vintage Upright"] and before["settings"] != wanted
            # Logic draws the strip again with the load (13.0.1), so the samples can miss the new value; a third one fails.
            and after["settings"] == wanted and bool(readings) and all(values in (before["settings"], wanted) for values in readings)
            and reply.get("state") == "A" and reply.get("verified") is True)


def timed_load(it, params, before=None, readings=None):
    log = it.out / "server.stderr" if isinstance(it.out, Path) else None
    offset = log.stat().st_size if log and log.exists() else 0
    if before is not None and log is not None:
        controls = []
        if snapshot(it, controls) != before:
            raise RuntimeError("changed before sampling retained row")
        front, start = it.front(), time.monotonic()
        request = it.submit("tools/call", {"name": "logic_tracks", "arguments": {
            "command": "set_instrument", "params": params}})
        # Live.receive ignores notifications and parks replies for other requests.
        with ThreadPoolExecutor(1) as pool:
            response = pool.submit(it.receive, request)
            while not response.done():
                values = [it.get(c, "AXDescription") if c is not None else "Master" for c in controls]
                if not values or not all(values):
                    controls = []
                    try:
                        values = snapshot(it, controls)["settings"]
                    except (ValueError, RuntimeError, StopIteration, TypeError):
                        controls = []
                        time.sleep(.015)
                        continue
                if not response.done() and (not readings or values != readings[-1]):
                    readings.append(values)
                time.sleep(.015)
            result = response.result().get("result", {})
        reply, refused = it.record_reply("tracks.set_instrument", params, front, start, result)
        it.note(retained_settings=readings)
        print("RETAINED SETTINGS", readings, flush=True)
    else:
        start = time.monotonic()
        reply, refused = it.call("tracks.set_instrument", params)
    elapsed = time.monotonic() - start
    if log and log.exists():
        with log.open("rb") as stream:
            stream.seek(offset)
            timings = phases(stream.read().decode(errors="replace"), elapsed)
        it.note(load=params, seconds=elapsed, phases=timings)
        print("TIMING", params["expected_name"], params["path"], f"total={elapsed:.3f}s",
              *(f"{key}={value:.3f}s" for key, value in timings), flush=True)
    return reply, refused


def skip_tables(it):
    # Live's normal walk descends into the Browser's thousands of cells.
    walk = it.ax.walk

    def outside(element, depth_left, depth=0):
        if it.get(element, "AXRole") in ("AXTable", "AXOutline", "AXBrowser"):
            yield element, depth
        else:
            yield from walk(element, depth_left, depth)
    it.ax.walk = outside


def pane(it, name, visible):
    button = it.pane(name)
    if button is None or it.get(button, "AXValue") not in (0, 1):
        raise RuntimeError(f"unreadable {name}")
    if it.get(button, "AXValue") != visible:
        it.ax.perform(button, "AXPress")
        time.sleep(1.8)
    if it.get(button, "AXValue") != visible:
        raise RuntimeError(f"could not set {name} to {visible}")


def browser(it):
    toggle, = [e for e, _ in it.ax.walk(it.window(), 12)
               if it.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
    panel = it.get(toggle, "AXParent")
    field, = [e for e in it.ax.children(panel) if it.get(e, "AXRole") == "AXTextField"]
    table = next(e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXTable")
    return panel, field, table


def presentation(it, choose_name=False, choose_relevance=False):
    panel, _, table = browser(it)
    nodes = [e for e, _ in it.ax.walk(panel, 12)]
    toggle, = [e for e in nodes if it.get(e, "AXIdentifier") == "replaceOnSelectionButton"]
    replace = it.get(toggle, "AXValue")
    if replace not in (0, 1):
        raise RuntimeError("unreadable Replace on Selection")
    categories = {}
    for key in ("All", "Loops", "Instruments", "Effects", "Presets"):
        control, = [e for e in nodes if it.get(e, "AXRole") == "AXCheckBox"
                    and it.L.matches(it.get(e, "AXDescription"), "patchBrowser" + key)]
        categories[key] = it.get(control, "AXValue")
    if any(v not in (0, 1) for v in categories.values()) or sum(categories.values()) != 1:
        raise RuntimeError(f"unreadable Browser categories {categories}")
    bar = it.get(it.get(table, "AXParent"), "AXVerticalScrollBar")
    offset = it.get(bar, "AXValue") if bar is not None else None
    if bar is not None and offset is None:
        raise RuntimeError("unreadable Browser scroll position")
    more, = [e for e in nodes if it.get(e, "AXRole") == "AXButton"
             and it.L.matches(it.get(e, "AXDescription"), "patchBrowserMore")]
    hosts = [more, panel, it.window(), it.app()]
    parent = more
    for _ in range(12):
        parent = it.get(parent, "AXParent")
        if parent is None or parent == hosts[2]:
            break
        if parent not in hosts:
            hosts.append(parent)

    def menus():
        return [m for host in hosts for m in it.ax.children(host) if it.get(m, "AXRole") == "AXMenu"]
    if menus() or it.ax.perform(more, "AXPress"):
        raise RuntimeError("could not open a distinct Browser More menu")
    owned = None
    try:
        for _ in range(20):
            time.sleep(.06)
            for menu in menus():
                groups = [g for g in it.ax.children(menu) if it.L.matches(it.get(g, "AXTitle"), "patchBrowserSortBy")]
                if not groups:
                    continue
                group, = groups
                owned = menu
                submenus = [m for m in it.ax.children(group) if it.get(m, "AXRole") == "AXMenu"]
                if len(submenus) != 1:
                    continue
                items = it.ax.children(submenus[0])
                marks = [it.get(i, "AXTitle") for i in items if it.get(i, "AXMenuItemMarkChar")]
                sort = "patchBrowserRelevance" if choose_relevance else "patchBrowserName"
                if (choose_name or choose_relevance) and marks and not any(it.L.matches(m, sort) for m in marks):
                    choices = [i for i in items if it.get(i, "AXRole") == "AXMenuItem"
                               and it.L.matches(it.get(i, "AXTitle"), sort)]
                    if len(choices) != 1 or it.get(choices[0], "AXEnabled") != 1 or it.ax.perform(choices[0], "AXPress"):
                        raise RuntimeError(f"Browser Sort By > {sort} unavailable")
                    owned = None
                    time.sleep(.5)
                    return presentation(it)
                if marks and all(marks):
                    return dict(categories=categories, sort=marks, scroll=offset, replace=replace)
        raise RuntimeError("unreadable Browser sort marks")
    finally:
        if owned is not None and it.ax.perform(owned, "AXCancel"):
            raise RuntimeError("could not dismiss Browser More menu")


def snapshot(it, controls_out=None):
    tracks = it.read_tracks()
    mixer, = it.project_mixers(it.window())
    strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
    selected, = it.get(mixer, "AXSelectedChildren")
    settings, names = [], []
    for strip in strips:
        controls = it.ax.children(strip)
        name, = [it.get(c, "AXValue") for c in controls if it.get(c, "AXRole") == "AXTextField"
                 and it.L.matches(it.get(c, "AXDescription"), "mixerStripNameField")]
        setting_controls = [c for c in controls if it.get(c, "AXRole") == "AXButton"
                    and (it.get(c, "AXHelp") or "").startswith(("Setting button.", "설정 버튼."))]
        buttons = [it.get(c, "AXDescription") for c in setting_controls]
        if controls_out is not None:
            controls_out.append(setting_controls[0] if setting_controls else None)
        if (not buttons and len(names) >= len(tracks)
                and sum(it.get(c, "AXRole") == "AXSlider" for c in controls) == 1
                and any(it.get(c, "AXRole") == "AXButton" and it.L.matches(
                    it.get(c, "AXDescription"), "masterStripDimButton") for c in controls)):
            buttons = [name]
        setting, = buttons
        if not name or not setting:
            raise RuntimeError("unreadable strip")
        names.append(name)
        settings.append(setting)
    panel, field, table = browser(it)
    rows = it.get(table, "AXSelectedRows")
    search = it.get(field, "AXValue")
    if rows is None or search is None or names[:len(tracks)] != tracks:
        raise RuntimeError("unreadable selection/search or Mixer differs from headers")
    # Search chips are AXButtons without a unique identifier. Compare the
    # entire button inventory outside the table, including duplicate chips.
    buttons = sorted((it.get(e, "AXIdentifier") or "", it.get(e, "AXDescription") or "",
                      it.get(e, "AXTitle") or "") for e, _ in it.ax.walk(panel, 12)
                     if it.get(e, "AXRole") == "AXButton")
    filters = buttons if any(key == "xmark.circle.fill" for key, _, _ in buttons) else []
    row_names = [row_text(it, row) for row in rows]
    return dict(names=names, settings=settings, tracks=tracks, selected=it.read_tracks_selected(),
                strip=strips.index(selected), search=search, filters=filters, rows=row_names)


def row_text(it, row):
    return next((value for cell in it.ax.children(row) for child in it.ax.children(cell)
                 if it.get(child, "AXRole") == "AXStaticText" and (value := it.get(child, "AXValue"))), None)


def restored_rows(it, wanted):
    rows = it.get(browser(it)[2], "AXRows")
    if rows is None:
        return dict(error="AXRows unreadable")
    names = [row_text(it, row) for row in rows[:100]]
    return dict(total=len(rows), checked=len(names), matches=[i for i, name in enumerate(names) if name == wanted],
                unreadable=[i for i, name in enumerate(names) if name is None])


def prepare_tracks(it):
    # Rename's exclusive selection check needs a readable Mixer. Read the
    # header and selected strip separately, including after each redraw.
    pane(it, "library", False)
    pane(it, "inspector", True)
    pane(it, "mixer", True)
    targets = ["Probe A", "Probe B"]

    def observe(index):
        mixer, = it.project_mixers(it.window())
        strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
        selected = it.get(mixer, "AXSelectedChildren")
        fields = [e for e in it.ax.children(strips[index]) if it.get(e, "AXRole") == "AXTextField"
                  and it.L.matches(it.get(e, "AXDescription"), "mixerStripNameField")]
        field, = fields
        state = dict(headers=it.read_tracks(), selected=it.read_tracks_selected(),
                     strip=it.get(field, "AXValue"), index=index,
                     selected_strips=None if selected is None else [strips.index(x) for x in selected])
        it.note(fixture=state)
        return state

    for name, original in zip(targets, ["Deluxe Classic", "Studio Grand"]):
        tracks = it.read_tracks()
        if tracks.count(original) != 1:
            raise RuntimeError(f"missing unique fixture track {original}: {tracks}")
        index = tracks.index(original)
        it.call("tracks.select", dict(index=index))
        time.sleep(.3)
        before = observe(index)
        if (before["headers"] != tracks or before["strip"] != original
                or before["selected"] != [index] or before["selected_strips"] != [index]):
            raise RuntimeError(f"fixture selection mismatch {before}")
        reply, refused = it.call("tracks.rename", dict(index=index, name=name))
        after = observe(index)
        tracks[index] = name
        if refused or reply.get("state") != "A" or after["headers"] != tracks or after["strip"] != name:
            raise RuntimeError(f"fixture rename to {name} failed: {reply}, observed {after}")
    return targets


def remove_seed(it, chip, typed):
    panel, field, _ = browser(it)
    if it.get(field, "AXValue") == typed:
        if it.ax.set(field, "AXValue", ""):
            raise RuntimeError("could not clear probe text")
    buttons = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXButton"
               and it.get(e, "AXDescription") == chip]
    if len(buttons) != 1 or it.ax.perform(buttons[0], "AXPress"):
        raise RuntimeError(f"cannot remove unique probe filter {chip}: {len(buttons)} buttons")
    time.sleep(1)


def prime_unfiltered(it, index, loaded, patch):
    # Restoring a filter can hide the selection. Establish a fresh load
    # on A without a chip and account for both changes across all strips.
    state = snapshot(it)
    if state != dict(loaded, search="", filters=[], rows=state["rows"]):
        raise RuntimeError(f"unexpected state after removing probe filter {state}")
    if state["rows"] == [patch]:
        return state
    return unfiltered_loads(it, index, state, ("Studio Grand", patch))


def unfiltered_loads(it, index, state, sequence, closed_check=None):
    for position, wanted in enumerate(sequence):
        before = snapshot(it)
        if (before != dict(state, rows=before["rows"]) or before["selected"] != [index]
                or before["strip"] != index or before["settings"][index] == wanted
                or before["search"] or before["filters"]):
            raise RuntimeError(f"invalid unfiltered start for {wanted}: {before}")
        state = before
        closed = closed_check is not None and position == 0
        if closed:
            pane(it, "library", False)
        reply, refused = timed_load(it, dict(index=index, expected_name="Probe A",
                                  path="Acoustic Piano/" + wanted))
        time.sleep(1)
        if closed:
            stayed_closed = it.get(it.pane("library"), "AXValue") == 0
            pane(it, "library", True)
        observed = snapshot(it)
        it.note(prime=wanted, before=state, after=observed)
        expected = dict(state, settings=state["settings"].copy(), rows=observed["rows"])
        expected["settings"][index] = wanted
        if closed:
            closed_check("load_from_closed", stayed_closed and not refused and reply.get("state") == "A"
                         and observed == expected, (stayed_closed, observed))
        if refused or reply.get("state") != "A" or observed != expected:
            evidence = restored_rows(it, wanted)
            it.note(wanted=wanted, restored_table=evidence)
            print("RESTORED TABLE", wanted, evidence, flush=True)
            raise RuntimeError(f"unconfirmed {wanted} on A: {reply}, observed {observed}")
        state = observed
    return state


def prepare_browser(it, index):
    step = "Browser shown"
    try:
        panel, field, _ = browser(it)
        step = "empty search and no active filters"
        text = it.get(field, "AXValue")
        if text is None or (text and it.ax.set(field, "AXValue", "")):
            raise RuntimeError("search field unavailable")
        clear = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXIdentifier") == "xmark.circle.fill"
                 and it.get(e, "AXRole") == "AXButton"]
        if clear:
            if (len(clear) != 1 or not it.L.matches(it.get(clear[0], "AXDescription"), "patchBrowserClear")
                    or it.ax.perform(clear[0], "AXPress")):
                raise RuntimeError("cannot clear active filters")
            time.sleep(.6)
        step = "Instruments category"
        panel = browser(it)[0]
        instruments, = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXCheckBox"
                        and it.L.matches(it.get(e, "AXDescription"), "patchBrowserInstruments")]
        if it.get(instruments, "AXValue") == 0:
            if it.ax.perform(instruments, "AXPress"):
                raise RuntimeError("Instruments press failed")
            time.sleep(.6)
        if it.get(instruments, "AXValue") != 1:
            raise RuntimeError("Instruments not selected")
        step = "Sort By > Name"
        view = presentation(it, choose_name=True)
        if not any(it.L.matches(mark, "patchBrowserName") for mark in view["sort"]):
            raise RuntimeError(f"observed marks {view['sort']}")
        step = "populated Instruments table"
        previous = None
        for _ in range(30):
            count = len(it.get(browser(it)[2], "AXRows") or [])
            if count >= 200 and count == previous:
                break
            previous = count
            time.sleep(.1)
        else:
            raise RuntimeError(f"last count {previous}")
        step = "Mixer and Browser readback"
        state = snapshot(it)
        it.note(browser_start=state, presentation=view, row_count=count)
        if state["search"] or state["filters"]:
            raise RuntimeError(f"search or filters still present: {state}")
        if view["categories"]["Instruments"] != 1 or view["replace"] != 1:
            raise RuntimeError(f"Instruments or Replace on Selection unavailable: {view}")
        if state["selected"] != [index] or state["strip"] != index:
            raise RuntimeError(f"Probe A not selected on both rail and Mixer: {state}")
        return state
    except (RuntimeError, ValueError, StopIteration, TypeError) as exc:
        raise RuntimeError(f"Browser setup failed at {step}: {exc}") from exc


def alternate_view(it, index, check):
    panel = browser(it)[0]
    all_items, = [e for e, _ in it.ax.walk(panel, 12) if it.get(e, "AXRole") == "AXCheckBox"
                  and it.L.matches(it.get(e, "AXDescription"), "patchBrowserAll")]
    if it.ax.perform(all_items, "AXPress"):
        raise RuntimeError("could not seed All")
    time.sleep(.6)
    before = presentation(it, choose_relevance=True)
    if before["categories"]["All"] != 1 or not any(it.L.matches(m, "patchBrowserRelevance") for m in before["sort"]):
        raise RuntimeError(f"All and Relevance not established: {before}")
    unfiltered_loads(it, index, snapshot(it), ("Vintage Upright",))
    after = presentation(it)
    check("alternate_view", before == after, (before, after))
    state = prepare_browser(it, index)
    unfiltered_loads(it, index, state, ("Studio Grand",))


def patches(it, check):
    skip_tables(it)
    targets = prepare_tracks(it)
    # Select while the Mixer still has the width it had during rename.
    index = it.read_tracks().index(targets[0])
    reply, refused = it.call("tracks.select", dict(index=index))
    if refused or it.read_tracks_selected() != [index]:
        raise RuntimeError(f"fixture selection of Probe A failed before opening Browser: {reply}")
    smart = it.get(it.pane("smartControls"), "AXValue")
    if smart not in (0, 1):
        raise RuntimeError("Smart Controls unreadable")
    _, refused = it.call("navigate.toggle_view", {"view": "library"})
    time.sleep(1.8)
    now = it.get(it.pane("smartControls"), "AXValue")
    visible = it.read_library_visible()
    if refused or smart != now or not visible:
        check("toggle_library_only", False, dict(browser_visible=visible, smart_before=smart,
                                                smart_after=now, refused=refused))
        return
    # A retained filter may leave a visible table empty. Prove the table
    # came from toggle_view before changing anything in the Browser.
    try:
        table = browser(it)[2]
    except (ValueError, StopIteration, TypeError) as exc:
        raise RuntimeError("Browser shown but patch table unavailable after toggle_view") from exc
    populated = bool(it.get(table, "AXRows"))
    if populated:
        check("toggle_library_only", True, "")
    chip, typed = "Vintage", "warm pad"
    state = prepare_browser(it, index)
    if not populated:
        check("toggle_library_only", True, "")  # stable, populated table after clearing the search
    unfiltered_loads(it, index, state, ("Vintage Upright", "Studio Grand") * 3, check)
    check("unfiltered_pairs", True, "")
    alternate_view(it, index, check)
    field = browser(it)[1]
    if it.ax.set(field, "AXValue", chip) or it.ax.perform(field, "AXConfirm"):
        raise RuntimeError("could not seed an existing filter")
    time.sleep(1)
    seeded = {"chip": True}
    try:
        verify_loads(it, check, targets, chip, typed, seeded)
    finally:
        if seeded["chip"]:
            remove_seed(it, chip, typed)
        elif it.get(browser(it)[1], "AXValue") == typed:
            if it.ax.set(browser(it)[1], "AXValue", ""):
                raise RuntimeError("could not clear probe text")


def verify_loads(it, check, targets, chip, typed, seeded):
    patch = "Vintage Upright"
    restored = True
    for name in targets:
        index = it.read_tracks().index(name)
        if name == targets[1]:
            # Keep the retained row in view. The narrower toolbar can hide
            # the type filters, so select the uniquely named fixture strip.
            current = snapshot(it)
            mixer, = it.project_mixers(it.window())
            strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
            if (current["names"].count(name) != 1 or current["names"][index] != name
                    or it.strip(strips[index])["name"] != name
                    or it.ax.set(mixer, "AXSelectedChildren", [strips[index]])):
                raise RuntimeError(f"cannot select fixture strip {name}: {current}")
            time.sleep(.6)
        if name == targets[0] or not seeded["chip"]:
            it.ax.set(browser(it)[1], "AXValue", typed)
        before = snapshot(it)
        if before["search"] != typed or (seeded["chip"] and not any(desc == chip for _, desc, _ in before["filters"])):
            raise RuntimeError(f"missing prior search or filter {before}")
        prior = presentation(it)
        it.note(before=before, presentation=prior)
        if before["selected"] != [index] or before["strip"] != index or before["settings"][index] == patch:
            raise RuntimeError(f"invalid starting track {before}")
        if name == targets[1]:
            held = before["rows"] == [patch] and before["settings"] == after["settings"]
            check("retained_on_B", held, before)
            if not held:
                return
        readings = []
        reply, refused = timed_load(it, dict(index=index, expected_name=name, path="Acoustic Piano/" + patch),
                                    before if name == targets[1] else None, readings)
        time.sleep(1)
        after = snapshot(it)
        current = presentation(it)
        it.note(after=after, presentation=current)
        restored &= prior == current
        expected = dict(before, settings=before["settings"].copy(), rows=after["rows"])
        expected["settings"][index] = patch
        restored &= all(before[k] == after[k] for k in ("search", "filters", "selected", "strip"))
        ok = after["rows"] in ([], [patch]) and after == expected and not refused and reply.get("state") == "A"
        if name == targets[1]:
            check("load_only_B", ok and retained_load(before, after, readings, reply),
                  (after, reply, readings))
            check("browser_and_selection", restored, after)
            return
        check("load_only_A", ok, (after, reply.get("state"), reply.get("error")))
        if not ok:
            return
        if name == targets[0] and not after["rows"]:
            remove_seed(it, chip, typed)
            seeded["chip"] = False
            after = prime_unfiltered(it, index, after, patch)


if __name__ == "__main__":
    run(patches, "toggle_library_only", "load_from_closed", "unfiltered_pairs", "alternate_view", "load_only_A", "retained_on_B", "load_only_B", "browser_and_selection")
