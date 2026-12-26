#!/usr/bin/env python3
"""Load the same retained Browser row on two named tracks of a disposable project."""
import time

from probe_2001 import run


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


def snapshot(it):
    tracks = it.read_tracks()
    mixer, = it.project_mixers(it.window())
    strips = [e for e in it.ax.children(mixer) if it.get(e, "AXRole") == "AXLayoutItem"]
    selected, = it.get(mixer, "AXSelectedChildren")
    settings, names = [], []
    for strip in strips:
        controls = it.ax.children(strip)
        name, = [it.get(c, "AXValue") for c in controls if it.get(c, "AXRole") == "AXTextField"
                 and it.L.matches(it.get(c, "AXDescription"), "mixerStripNameField")]
        buttons = [it.get(c, "AXDescription") for c in controls if it.get(c, "AXRole") == "AXButton"
                    and (it.get(c, "AXHelp") or "").startswith(("Setting button.", "설정 버튼."))]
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


def unfiltered_loads(it, index, state, sequence):
    for wanted in sequence:
        before = snapshot(it)
        if (before != dict(state, rows=before["rows"]) or before["selected"] != [index]
                or before["strip"] != index or before["settings"][index] == wanted
                or before["search"] or before["filters"]):
            raise RuntimeError(f"invalid unfiltered start for {wanted}: {before}")
        state = before
        reply, refused = it.call("tracks.set_instrument", dict(index=index, expected_name="Probe A",
                                  path="Acoustic Piano/" + wanted))
        time.sleep(1)
        observed = snapshot(it)
        it.note(prime=wanted, before=state, after=observed)
        expected = dict(state, settings=state["settings"].copy(), rows=observed["rows"])
        expected["settings"][index] = wanted
        if refused or reply.get("state") != "A" or observed != expected:
            evidence = restored_rows(it, wanted)
            it.note(wanted=wanted, restored_table=evidence)
            print("RESTORED TABLE", wanted, evidence, flush=True)
            raise RuntimeError(f"unconfirmed {wanted} on A: {reply}, observed {observed}")
        state = observed
    return state


def patches(it, check):
    skip_tables(it)
    targets = prepare_tracks(it)
    smart = it.get(it.pane("smartControls"), "AXValue")
    if smart not in (0, 1):
        raise RuntimeError("Smart Controls unreadable")
    _, refused = it.call("navigate.toggle_view", {"view": "library"})
    time.sleep(1.8)
    now = it.get(it.pane("smartControls"), "AXValue")
    panel, field, table = browser(it)
    shown = (not refused and smart == now and it.read_library_visible()
             and bool(it.get(table, "AXRows")))
    check("toggle_library_only", shown, (smart, now, it.read_library_visible()))
    if not shown:
        return
    chip, typed = "Vintage", "warm pad"
    initial = snapshot(it)
    if initial["filters"] or initial["search"]:
        raise RuntimeError(f"need an unfiltered fixture Browser before seeding {initial}")
    index = it.read_tracks().index(targets[0])
    it.call("tracks.select", dict(index=index))
    time.sleep(.6)
    state = snapshot(it)
    unfiltered_loads(it, index, state, ("Vintage Upright", "Studio Grand") * 3)
    check("unfiltered_pairs", True, "")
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
        it.call("tracks.select", dict(index=index))
        time.sleep(.6)
        if name == targets[0] or not seeded["chip"]:
            it.ax.set(browser(it)[1], "AXValue", typed)
        before = snapshot(it)
        if before["search"] != typed or (seeded["chip"] and not any(desc == chip for _, desc, _ in before["filters"])):
            raise RuntimeError(f"missing prior search or filter {before}")
        it.note(before=before)
        if before["selected"] != [index] or before["strip"] != index or before["settings"][index] == patch:
            raise RuntimeError(f"invalid starting track {before}")
        if name == targets[1]:
            held = before["rows"] == [patch] and before["settings"] == after["settings"]
            check("retained_on_B", held, before)
            if not held:
                return
        reply, refused = it.call("tracks.set_instrument", dict(index=index, expected_name=name,
                                 path="Acoustic Piano/" + patch))
        time.sleep(1)
        after = snapshot(it)
        it.note(after=after)
        expected = dict(before, settings=before["settings"].copy(), rows=after["rows"])
        expected["settings"][index] = patch
        restored &= all(before[k] == after[k] for k in ("search", "filters", "selected", "strip"))
        ok = after["rows"] in ([], [patch]) and after == expected and not refused and reply.get("state") == "A"
        check("load_only_" + name[-1], ok, (after, reply.get("state"), reply.get("error")))
        if not ok:
            return
        if name == targets[0] and not after["rows"]:
            remove_seed(it, chip, typed)
            seeded["chip"] = False
            after = prime_unfiltered(it, index, after, patch)
    check("browser_and_selection", restored, after)


if __name__ == "__main__":
    run(patches, "toggle_library_only", "unfiltered_pairs", "load_only_A", "retained_on_B", "load_only_B", "browser_and_selection")
