#!/usr/bin/env python3
"""#2048 findings 1-3, read beside the server on a copy of the fixture.

insert: a new software instrument track, insert_plugin Compressor into slot 0, get_inventory, remove_plugin
        slot 0, with the instrument loaded and taken out, the Mixer's MIDI Effects row shown and hidden.
rows:   with that track's instrument slot empty and every Channel Strip Component shown, an Aux made by a
        Send from track 0 and removed with its receipt.
two:    two Auxes from track 0; the first asked first (refused while the second stands), and the first removed last.
The probe reads each strip itself (AX rows and frames, records.jsonl) and puts back every Mixer row it changed.
--phase every, or any of insert,rows,two joined by commas (default every). Run under LIVE.lock, no open documents."""
import sys
import time

from probe_299 import call as held, independent, require, run
from probe_slot_kinds import components, modes, select_mode

PHASE = "every"
if "--phase" in sys.argv:
    at = sys.argv.index("--phase")
    PHASE = sys.argv[at + 1]
    del sys.argv[at:at + 2]
PHASES = ("insert", "rows", "two") if PHASE == "every" else tuple(PHASE.split(","))
CASES = ("loaded-shown", "loaded-hidden", "empty-hidden", "empty-shown")
if "--cases" in sys.argv:
    at = sys.argv.index("--cases")
    CASES = tuple(sys.argv[at + 1].split(","))
    del sys.argv[at:at + 2]
KEYS = "Probe Keys"

points = []
if "insert" in PHASES:
    points += [f"{step}-{case}" for case in CASES for step in ("insert", "remove")]
if "rows" in PHASES:
    points += ["aux-empty-all-rows"]
if "two" in PHASES:
    points += ["two-first-first", "two-first-last"]
points += ["rows-restored"]


def rows(it, strip):
    """Every direct child of a strip, as the probe reads it."""
    out = []
    for k in it.ax.children(strip):
        frame = it.ax.frame(k)
        row = dict(role=it.get(k, "AXRole"), sub=it.get(k, "AXSubrole"), desc=it.get(k, "AXDescription"),
                   title=it.get(k, "AXTitle"), help=(it.get(k, "AXHelp") or "")[:60],
                   frame=frame and [round(x, 1) for x in frame])
        kids = it.ax.children(k)
        if kids:
            row["kids"] = [[it.get(c, "AXRole"), it.get(c, "AXDescription")] for c in kids]
        out.append(row)
    return out


def strip_of(it, name):
    found = [e for n, e in it.named_strips(it.mixer_area()) if n == name]
    require(len(found) == 1, f"strip {name!r} found {len(found)} times")
    return found[0]


def plugin_groups(it, strip):
    """Occupied plug-in rows (bypass box and open button), top of the strip first: (name, y, element)."""
    found = []
    for k in it.ax.children(strip):
        if it.get(k, "AXRole") != "AXGroup":
            continue
        kids = it.ax.children(k)
        box = any(it.get(c, "AXRole") == "AXCheckBox" for c in kids)
        buttons = sum(it.get(c, "AXRole") == "AXButton" for c in kids)
        frame = it.ax.frame(k)
        if box and buttons >= 2 and frame and 12 <= frame[3] <= 24:
            found.append((it.get(k, "AXDescription"), frame[1], k))
    return sorted(found, key=lambda g: g[1])


def audio_slot_buttons(it, strip):
    ys = []
    for k in it.ax.children(strip):
        frame = it.ax.frame(k)
        if (it.get(k, "AXRole") == "AXButton" and frame and frame[3] >= 12
                and it.L.matches(it.get(k, "AXDescription") or "", "audioPluginSlotLabel")):
            ys.append(frame[1])
    return sorted(ys)


def look(it, stage, case):
    strip = strip_of(it, KEYS)
    seen = rows(it, strip)
    groups = [(n, y) for n, y, _ in plugin_groups(it, strip)]
    it.note(strip_read=stage, case=case, groups=groups, audio_slots=audio_slot_buttons(it, strip), rows=seen)
    return groups


def menu_under(it, anchor):
    """The open AXMenu holding a No Plug-in item, searched as the server does (from the application, eight
    levels down), without descending into other strips. None when there is none."""
    strip = it.get(it.get(anchor, "AXParent"), "AXParent")
    skip = {"AXStaticText", "AXSlider", "AXTextField", "AXRow", "AXCell", "AXColumn", "AXImage", "AXValueIndicator"}
    level = [it.app()]
    for _ in range(9):
        below = []
        for e in level:
            role = it.get(e, "AXRole")
            if role == "AXMenu" and any(it.L.matches(it.get(k, "AXTitle") or "", "pluginSlotNoPluginMenuItem")
                                        for k in it.ax.children(e)):
                return e
            if role in skip or (role == "AXLayoutItem" and e != strip):
                continue
            below.extend(it.ax.children(e))
        level = below
    return None


def no_plugin(it, group):
    """Empty a slot the way a user does: its list button, then No Plug-in."""
    buttons = [b for b in it.ax.children(group) if it.get(b, "AXRole") == "AXButton"
               and it.L.matches(it.get(b, "AXDescription") or "", "pluginSlotListControl")]
    require(len(buttons) == 1, f"list buttons: {len(buttons)}")
    require(menu_under(it, buttons[0]) is None, "a menu is already open")
    if it.ax.perform(buttons[0], "AXShowMenu") != 0:
        it.ax.perform(buttons[0], "AXPress")
    menu = None
    for _ in range(40):
        menu = menu_under(it, buttons[0])
        if menu is not None:
            break
        time.sleep(.05)
    if menu is None:
        it.note(no_plugin_menu="not found")
        for e, _ in it.ax.walk(it.window(), 10):
            if it.get(e, "AXRole") == "AXMenu":
                it.note(menu_left=[it.get(k, "AXTitle") for k in it.ax.children(e)][:8])
                it.ax.perform(e, "AXCancel")
    require(menu is not None, "no plug-in menu")
    it.note(no_plugin_menu_parent=[it.get(it.get(menu, "AXParent"), key) for key in ("AXRole", "AXDescription")])
    items = [e for e in it.ax.children(menu) if it.get(e, "AXRole") == "AXMenuItem"
             and it.L.matches(it.get(e, "AXTitle") or "", "pluginSlotNoPluginMenuItem")]
    if len(items) != 1:
        it.ax.perform(menu, "AXCancel")
        raise RuntimeError(f"No Plug-in items: {len(items)}")
    it.ax.perform(items[0], "AXPress")
    time.sleep(1.2)


def sweep_compressor(it, case):
    """Take off any Compressor left by a failed case, so the next case starts from the same strip."""
    for _ in range(2):
        left = [g for g in plugin_groups(it, strip_of(it, KEYS)) if g[0] == "Compressor"]
        if not left:
            return
        it.note(probe_removes="Compressor", case=case)
        no_plugin(it, left[0][2])
    require(False, "Compressor stays on the strip")


def midi_title(state):
    titles = [t for t in state if "MIDI" in t]
    require(len(titles) == 1, f"MIDI Effects component: {titles}")
    return titles[0]


def set_rows(it, wanted):
    """Switch Components one at a time until they read as `wanted`."""
    for _ in range(len(wanted) + 1):
        state = components(it)
        differ = [t for t in wanted if state.get(t) != wanted[t]]
        if not differ:
            return
        components(it, differ[0], state)
    require(components(it) == wanted, "Mixer rows did not settle")


def keys_track(it):
    """The software instrument track under test, made once: (index, instrument name at the start)."""
    if getattr(it, "keys", None):
        return it.keys
    before = it.read_tracks()
    held(it, "tracks.create_instrument")
    after = it.read_tracks()
    require(len(after) == len(before) + 1, "no new track")
    index = next(i for i in range(len(after)) if i >= len(before) or after[i] != before[i])
    held(it, "tracks.rename", index=index, name=KEYS)
    require(it.read_tracks()[index] == KEYS, f"rename: {it.read_tracks()}")
    groups = plugin_groups(it, strip_of(it, KEYS))
    it.note(keys_index=index, keys_groups=[(n, y) for n, y, _ in groups])
    require(len(groups) == 1, f"new instrument track should hold one instrument: {groups}")
    it.keys = (index, groups[0][0])
    return it.keys


def empty_instrument(it):
    index, instrument = keys_track(it)
    it.emptied = True
    groups = [g for g in plugin_groups(it, strip_of(it, KEYS)) if g[0] == instrument]
    if groups:
        no_plugin(it, groups[0][2])
    require(not plugin_groups(it, strip_of(it, KEYS)), "instrument did not go")
    return index


def instrument_title(state):
    """The Input / Instrument component: the item after MIDI Effects in the Mixer's own Components menu."""
    titles = list(state)
    return titles[titles.index(midi_title(state)) + 1]


def bare_titles(state):
    """The rows the outside tester of #2048 hides beside MIDI Effects: Setting, EQ, Group and Automation, and the
    Gain Reduction Meter, by their places in the Components menu around MIDI Effects."""
    titles = list(state)
    midi = titles.index(midi_title(state))
    return [titles[midi + k] for k in (-3, -2, -1, 5, 6)]


def insert_case(it, check, case, original):
    """loaded|empty - shown|hidden: the MIDI Effects row. -bare: that row, EQ, Setting, Gain Reduction Meter,
    Group and Automation hidden; -bare-norow: Input / Instrument too. loaded-norow: MIDI Effects shown and the Input /
    Instrument row hidden, where the instrument slot is not drawn (a guard: correct or refused untouched)."""
    loaded, norow = case.startswith("loaded"), case.endswith("norow")
    bare = "-bare" in case
    shown = not bare and (norow or case.endswith("shown"))
    wanted = dict(original)
    wanted[midi_title(original)] = shown
    wanted[instrument_title(original)] = not norow
    if bare:
        wanted.update({title: False for title in bare_titles(original)})
    index, instrument = keys_track(it)   # before its row is hidden: the instrument is read there
    require(not (loaded and getattr(it, "emptied", False)), "loaded cases go before empty ones")
    if not loaded:
        set_rows(it, original)
        empty_instrument(it)
    set_rows(it, wanted)
    before = look(it, "before", case)
    if bare:
        it.note(other_strips=case, strips=[[n, rows(it, e)] for n, e in it.named_strips(it.mixer_area()) if n != KEYS])
    expected_before = [instrument] if loaded and not norow else []
    require([n for n, _ in before] == expected_before, (case, before))
    inserted, refused = it.call("mixer.insert_plugin", dict(track=index, slot=0, plugin_name="Compressor",
                                                            confirmed=True))
    after = look(it, "after_insert", case)
    inventory, _ = it.call("plugins.get_inventory", dict(track=index))
    slots = it.audio_after = audio_slot_buttons(it, strip_of(it, KEYS))
    compressor = [y for n, y in after if n == "Compressor"]
    in_slot0 = [n for n, _ in after] == expected_before + ["Compressor"] and all(compressor[0] < y for y in slots)
    plugins = inventory.get("plugins") or []
    listed = [(p.get("insert"), p.get("name")) for p in plugins if p.get("occupied") is not False]
    listed += [("read_status", p.get("read_status")) for p in plugins if p.get("read_status") not in ("ok", "empty")]
    print(f"CASE {case} insert state={inserted.get('state')} error={inserted.get('error') or inserted.get('reason')} "
          f"chain={inserted.get('chain_change_reason')} logic_slot0={in_slot0} groups={after} inventory={listed}",
          flush=True)
    untouched = refused and inserted.get("write_attempted") is False and after == before
    with independent(it, f"insert-{case}"):
        check(f"insert-{case}", (norow and untouched) or (not refused and inserted.get("state") == "A" and in_slot0
              and listed == [(0, "Compressor")]), dict(reply=inserted, groups=after, inventory=listed))
    if norow and untouched:
        check(f"remove-{case}", True, "nothing inserted")
        return
    removed, refused = it.call("mixer.remove_plugin", dict(track=index, slot=0, plugin_name="Compressor",
                                                           confirmed=True))
    gone = look(it, "after_remove", case)
    print(f"CASE {case} remove state={removed.get('state')} error={removed.get('error') or removed.get('reason')} "
          f"groups={gone}", flush=True)
    with independent(it, f"remove-{case}"):
        check(f"remove-{case}", in_slot0 and not refused and removed.get("state") == "A"
              and [n for n, _ in gone] == expected_before, dict(reply=removed, groups=gone))
    sweep_compressor(it, case)


def new_aux(it, name):
    """An Aux made by a Send from track 0. State B with a receipt still leaves an Aux to take back; the
    caller's point needs State A (on 13.0.1 an unclassified instrument strip beside it gave B, unreadable_peers)."""
    params = dict(track=0, via="send", name=name)
    plan, refused = it.call("mixer.ensure_aux_bus_verified", params)
    require(not refused and plan.get("outcome") == "preview" and plan.get("write_attempted") is False, plan)
    made, refused = it.call("mixer.ensure_aux_bus_verified", dict(
        params, confirmed=True, allow_create_aux=True, idempotency_key=plan["idempotency_key"],
        confirmed_plan_hash=plan["confirmed_plan_hash"]))
    receipt = made.get("receipt") or (made.get("aux_lifecycle") or {}).get("receipt")
    print(f"AUX made {name} state={made.get('state')} reason={made.get('reason')} "
          f"unreadable_peers={made.get('unreadable_peers')}", flush=True)
    require(not refused and receipt, made)
    it.made_states = getattr(it, "made_states", []) + [made.get("state")]
    return receipt


def strip_names(it):
    return [n for n, _ in it.named_strips(it.mixer_area())]


def remove_aux(it, receipt, label):
    before = strip_names(it)
    reply, refused = it.call("mixer.remove_aux_bus_verified", dict(receipt=receipt, confirmed=True))
    after = strip_names(it)
    print(f"AUX {label} state={reply.get('state')} error={reply.get('error')} "
          f"changed={reply.get('changed_since')} unread={reply.get('side_chain_unread')} strips={len(before)}->{len(after)}",
          flush=True)
    return not refused and reply.get("state") == "A" and len(after) == len(before) - 1, reply


def aux_case(it, check, original):
    empty_instrument(it)
    set_rows(it, {title: True for title in original})
    names = strip_names(it)
    receipt = new_aux(it, "Probe return 1")
    it.note(aux_rows=rows(it, strip_of(it, KEYS)))
    ok, reply = remove_aux(it, receipt, "empty-all-rows")
    check("aux-empty-all-rows", ok and it.made_states[-1] == "A" and strip_names(it) == names, reply)


def two_case(it, check, order):
    """first: the first Aux asked first is refused untouched while the second stands (the strips differ from its
    receipt), then the second and the first go. last: the second goes, then the first."""
    names = strip_names(it)
    first = new_aux(it, f"Probe {order} 1")
    second = new_aux(it, f"Probe {order} 2")
    replies, ok = [], True
    if order == "first":
        before = strip_names(it)
        reply, refused = it.call("mixer.remove_aux_bus_verified", dict(receipt=first, confirmed=True))
        print(f"AUX first-while-second state={reply.get('state')} error={reply.get('error')} "
              f"changed={reply.get('changed_since')}", flush=True)
        ok = refused and reply.get("write_attempted") is False and strip_names(it) == before
        replies.append(reply)
    for receipt, label in ((second, "second"), (first, "first-after-second")):
        done, reply = remove_aux(it, receipt, label)
        ok, replies = ok and done, replies + [reply]
    check(f"two-first-{order}", ok and it.made_states[-2:] == ["A", "A"] and strip_names(it) == names, replies)


def measure(it, check):
    original, presentation = components(it), modes(it)[0]
    it.note(components_at_start=original, presentation=presentation)
    try:
        if "insert" in PHASES:
            for case in CASES:
                with independent(it, f"insert-{case}", f"remove-{case}"):
                    insert_case(it, check, case, original)
        if "rows" in PHASES or "two" in PHASES:
            select_mode(it, "mixerPresentationAll")   # every Aux strip counts
        if "rows" in PHASES:
            with independent(it, "aux-empty-all-rows"):
                aux_case(it, check, original)
        if "two" in PHASES:
            set_rows(it, original)
            for order in ("first", "last"):
                with independent(it, f"two-first-{order}"):
                    two_case(it, check, order)
    finally:
        set_rows(it, original)
        select_mode(it, presentation)
        check("rows-restored", components(it) == original and modes(it)[0] == presentation, "Mixer rows not put back")


if __name__ == "__main__":
    raise SystemExit(run(points, measure, timeout=1100, surface=False))
