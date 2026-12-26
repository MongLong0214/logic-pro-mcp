"""Positive controls that change the fixture and read the change back through the probe.

A positive control is a reading a broken probe cannot produce (PR #1033 review, coverage gap): a
probe that returns zeros or nothing must FAIL it. So each control here puts a known, non-empty
state into the reset fixture, reads it through the registered probe, then puts the state back and
reads again. The judgement is the probe's `known` predicate in probes.REGISTRY, over what is
recorded here; nothing in this module decides a pass.

  track_flags_ax    Mute, Solo and Record Enable of the fixture's `flag_track`, each alone, set
                    through the product's logic_tracks tools and confirmed by the probe with a
                    bounded wait, then unset the same way. The probe must see that flag on that
                    track and nothing else set, then every track at 0 again.
  routing_slots_ax  The known input label of the fixture's `input_strip` (Apple's `Input` row + " 1":
                    #291 read 입력 1 / Eingang 1 / Input 1 / 入力 1 on strip 1 in ko/de/en/ja,
                    ~/lpm-evidence/291-ten/<lproj>/*/live_291_*.evidence.json), and a send:
                    the strip's first send slot is pressed by AX, and the highest-numbered bus in its
                    menu is chosen (Apple's `Bus` row + a number; #291 chose 버스 256 / Bus 256 the
                    same way, record 291e/<lproj>/send/menu). The probe must see that strip, and only
                    it, with an occupied send; the fixture is then reset (Don't Save + reopen) and
                    the probe must see no occupied send again.

The send is chosen through the menu the slot opens, by the item's title: no coordinates. Menus the
press leaves open are closed by screen.settle_to_clean, which sends Escape only for a measured menu.
"""

import re

from . import cfbridge, fixture, obs, probes, screen
from . import locale as live_locale

FLAG_WAIT_S = 30.0
TOOL_TIMEOUT_S = 90.0
CALL_WAIT_S = 60.0
CALL_RETRY_S = 3.0
MENU_WAIT_S = 8.0
MENU_WALK_DEPTH = 14
SEND_WAIT_S = 10.0


# ---------------------------------------------------------------------------------------------
# track_flags_ax
# ---------------------------------------------------------------------------------------------

def _tool_succeeded(call):
    return isinstance(call.get("body"), dict) and call["body"].get("success") is True


def set_track_flag(server, lproj, spec, flag, value):
    """logic_tracks <flag> on the fixture's flag_track, retried (bounded) while the product reports
    no success, then a bounded wait for the probe to read that flag alone set (value 1) or nothing
    set (value 0). Every attempt and every probe sample is kept, raw.

    The retry is for the builder, not the probe: on 2026-09-27 (de) the first Mute after the server
    started came back channels_exhausted in 1.5 s, and the Solo sent after the 30 s probe wait
    worked through the MCU rung (verify-live-selftest/c07f3f1c)."""
    index = spec["flag_track"]
    calls = obs.wait_until(
        lambda: server.tool("logic_tracks", flag, {"index": index, "enabled": bool(value)},
                            timeout_s=TOOL_TIMEOUT_S),
        CALL_WAIT_S, interval_s=CALL_RETRY_S, done=_tool_succeeded)
    shown = flag if value else None
    waited = obs.wait_until(lambda: probes.run("track_flags_ax", {"lproj": lproj}), FLAG_WAIT_S,
                            interval_s=1.0, done=lambda run: probes.flags_show(spec, run, shown))
    return {"flag": flag, "index": index, "value": value,
            "calls": [sample["result"] for sample in calls["samples"]],
            "call_wait": {k: calls[k] for k in ("timed_out", "elapsed_s", "polls")},
            "wait": {k: waited[k] for k in ("timed_out", "elapsed_s", "polls")},
            "last": waited["last"]}


def track_flags_control(lproj, server, spec):
    """Each flag in turn, alone: set, read, unset, read. One at a time because Logic draws a soloed
    track's own Mute as 0 while it is soloed (measured 2026-09-27 ko: mute 1 -> 0 on solo, back to
    1 after), so flags set together do not read back as set together."""
    record = {"target": spec["flag_track"],
              "pre": probes.run("track_flags_ax", {"lproj": lproj}), "cycles": []}
    for flag in probes.FLAG_COMMANDS:
        cycle = {"flag": flag, "set": set_track_flag(server, lproj, spec, flag, 1)}
        cycle["post"] = probes.run("track_flags_ax", {"lproj": lproj})
        cycle["unset"] = set_track_flag(server, lproj, spec, flag, 0)
        cycle["after"] = probes.run("track_flags_ax", {"lproj": lproj})
        record["cycles"].append(cycle)
    return record


# ---------------------------------------------------------------------------------------------
# routing_slots_ax
# ---------------------------------------------------------------------------------------------

def input_label(lproj, number=1):
    """Apple's `Input` row + " <number>", the label #291 read on the audio strip's input slot."""
    row = live_locale.apple_row(lproj, "Input")
    if not row["readable"]:
        return row
    return obs.readable(f"{row['value']} {number}", row=row)


def _mixer_menus(ax, mixer):
    children = ax.elements(mixer, "AXChildren")
    if children["status"] != cfbridge.AX_SUCCESS or children["elements"] is None:
        return None
    menus = []
    for child in children["elements"]:
        role, error = cfbridge.text_of(ax.value(child, "AXRole"))
        if error is not None or not role:
            return None
        if role == "AXMenu":
            menus.append(child)
    return menus


def _menu_items(ax, root):
    """Read only the popup attached to the retained Mixer, including its submenus."""
    items, menus = [], 0

    def walk(element, depth):
        nonlocal menus
        role, error = cfbridge.text_of(ax.value(element, "AXRole"))
        if error is not None or not role or (depth == 0 and role != "AXMenu"):
            raise RuntimeError("unreadable role inside the Send menu")
        if role == "AXMenu":
            menus += 1
        if role == "AXMenuItem":
            title, error = cfbridge.text_of(ax.value(element, "AXTitle"))
            if error is not None:
                raise RuntimeError("unreadable Send menu title")
            if title:
                enabled = ax.value(element, "AXEnabled")
                if enabled["status"] != cfbridge.AX_SUCCESS or type(enabled["value"]) is not bool:
                    raise RuntimeError("unreadable Send menu availability")
                items.append({"title": title, "enabled": enabled["value"], "element": element})
        children = ax.elements(element, "AXChildren")
        if children["status"] not in cfbridge.AX_ANSWERS:
            if children["status"] != cfbridge.AX_SUCCESS or children["elements"] is None:
                raise RuntimeError("unreadable Send menu children")
            if depth >= MENU_WALK_DEPTH and children["elements"]:
                raise RuntimeError("incomplete Send menu at the walk depth limit")
        for child in children["elements"] or []:
            walk(child, depth + 1)

    walk(root, 0)
    return menus, items


def _routing_read(ax, pid, lproj):
    retained = {}
    started = obs.now()
    raw = probes.routing_slots_command({"pid": pid, "lproj": lproj}, session=ax, retained=retained)
    return ({"t": started, "elapsed_s": obs.now() - started,
             "observation": probes.routing_slots_parse(raw)}, retained)


def select_send_bus(lproj, strip_index):
    """Choose the unique highest numbered Bus on the fixture's empty Send."""
    return _select_send(lproj, strip_index, bus=True)


def select_send_stereo(lproj, strip_index):
    """Choose the exact Stereo Output row on the fixture's empty Send."""
    return _select_send(lproj, strip_index, bus=False)


def _complete_mixer(observation):
    failures = observation.get("read_failures")
    return (observation.get("readable") is True and observation.get("mixer_found") is True
            and type(failures) is int and failures == 0)


def _select_send(lproj, strip_index, *, bus):
    record = {"strip": strip_index}
    pid = probes._single_logic_pid(None)
    record["pid"] = pid
    label = "Bus" if bus else "Stereo Output"
    row = live_locale.apple_row(lproj, label)
    record["bus_row" if bus else "stereo_row"] = row
    if not pid["readable"] or not row["readable"]:
        record["cause"] = f"no single Logic pid, or Apple's {label} row did not resolve"
        return record
    ax = cfbridge.AX(pid["value"])
    try:
        return _select_slot(ax, pid["value"], lproj, strip_index, bus, row, label, record)
    finally:
        ax.close()


def _select_slot(ax, pid, lproj, strip_index, bus, row, label, record):
    before, initial = _routing_read(ax, pid, lproj)
    record["before"] = {k: before.get(k) for k in ("t", "elapsed_s")}
    observation = before.get("observation") or {}
    strips = observation.get("strips") or []
    if not _complete_mixer(observation):
        record["cause"] = "the initial Mixer walk is incomplete"
        return record
    if type(strip_index) is not int or not 0 <= strip_index < len(strips) or not strips[strip_index]["sends"]:
        record["cause"] = "the strip or its send slot is not in the probe's reading"
        return record
    sends = strips[strip_index]["sends"]
    if len(sends) != 1 or sends[0].get("occupied") is not False:
        record["cause"] = "the strip does not have exactly one sole empty Send setup slot"
        return record
    send = sends[0]
    record["send_slot"] = {k: send.get(k) for k in ("description", "help", "path", "occupied")}
    mixer_path = observation["mixer_path"]
    if not mixer_path or tuple(mixer_path) not in initial:
        record["cause"] = "the Mixer parent was not observed"
        return record
    mixer = initial[tuple(mixer_path)]
    slot = initial[tuple(send["path"])]
    pressed = False
    try:
        found = ax.element_at(send["path"])
        if found["element"] is None:
            record["cause"] = "the send slot's path no longer resolves"
            record["resolve"] = {k: found[k] for k in found if k != "element"}
            return record
        help_text, help_error = cfbridge.text_of(ax.value(found["element"], "AXHelp"))
        if help_error is not None or help_text != send["help"]:
            record["cause"] = "the element at the path is not the send slot the probe read"
            record["help_at_path"] = help_text
            return record
        fresh, retained = _routing_read(ax, pid, lproj)
        fresh_observation = fresh.get("observation") or {}
        fresh_strips = fresh_observation.get("strips") or []
        record["pre_press"] = {k: fresh.get(k) for k in ("t", "elapsed_s")}
        if not _complete_mixer(fresh_observation):
            record["cause"] = "the pre-press Mixer walk is incomplete"
            return record
        if len(fresh_strips) != len(strips) or strip_index >= len(fresh_strips):
            record["cause"] = "the pre-press routing walk no longer has the same strip membership"
            return record
        fresh_sends = fresh_strips[strip_index].get("sends") or []
        if len(fresh_sends) != 1 or fresh_sends[0].get("occupied") is not False:
            record["cause"] = "the pre-press routing walk no longer has one sole empty Send slot"
            return record
        fresh_send = fresh_sends[0]
        record["pre_press"]["send_slot"] = {
            k: fresh_send.get(k) for k in ("description", "help", "path", "occupied")
        }
        compared = ("description", "help", "path", "occupied")
        if any(fresh_send.get(key) != send.get(key) for key in compared):
            record["cause"] = "the pre-press Send slot no longer matches the initially read slot"
            return record
        fresh_found = ax.element_at(fresh_send["path"])
        if fresh_found["element"] is None:
            record["cause"] = "the pre-press Send slot path no longer resolves"
            record["pre_press"]["resolve"] = {
                k: fresh_found[k] for k in fresh_found if k != "element"
            }
            return record
        fresh_help, help_error = cfbridge.text_of(ax.value(fresh_found["element"], "AXHelp"))
        if help_error is not None or fresh_help != fresh_send["help"]:
            record["cause"] = "the pre-press element does not carry the Send slot's help"
            record["pre_press"]["help_at_path"] = fresh_help
            return record
        if (fresh_observation["mixer_path"] != mixer_path
                or not ax.same(mixer, retained[tuple(mixer_path)])
                or not ax.same(slot, found["element"])
                or not ax.same(slot, retained[tuple(fresh_send["path"])])
                or not ax.same(slot, fresh_found["element"])):
            record["cause"] = "the pre-press Send slot identity replaced the initially read element"
            return record
        if _mixer_menus(ax, mixer) != []:
            record["cause"] = "the retained Mixer already has a menu or unreadable children"
            return record
        started = obs.now()
        # A failed opener can leave a popup. Measure every exit without sending
        # Escape to another window when menu ownership is uncertain.
        pressed = True
        record["press"] = {"status": ax.perform(fresh_found["element"], "AXPress"),
                           "elapsed_s": obs.now() - started}
        # Logic can open the Send popup while AXPress reports cannotComplete
        # (2026-09-12-routing-slot-menus.json). Still require the new owned menu below.
        if record["press"]["status"] not in (cfbridge.AX_SUCCESS, cfbridge.AX_CANNOT_COMPLETE):
            record["cause"] = "Send control press failed"
            return record

        pattern = re.compile(re.escape(row["value"]) + r"\s*([0-9]+)") if bus else None

        opened = None

        def destination_items():
            nonlocal opened
            roots = _mixer_menus(ax, mixer)
            if roots == [] and opened is None:
                return None
            if not roots or len(roots) != 1 or (opened is not None and not ax.same(opened, roots[0])):
                return None, [], None
            opened = roots[0]
            menus, items = _menu_items(ax, opened)
            enabled = [item for item in items if item["enabled"] is True]
            summary = {"menus": menus, "items": len(items)}
            if bus:
                numbered = [(int(m.group(1)), item) for item in enabled
                            for m in [pattern.fullmatch(item["title"] or "")] if m]
                if not numbered:
                    return None
                highest = max(number for number, _ in numbered)
                matching = [item for number, item in numbered if number == highest]
                summary.update(bus_items=len(numbered), highest=highest, titled_highest=len(matching))
            else:
                matching = [item for item in enabled if item["title"] == row["value"]]
                summary["stereo_items"] = len(matching)
            return (summary, matching, roots[0]) if matching else None

        waited = obs.wait_until(destination_items, MENU_WAIT_S, interval_s=0.5)
        record["menu_wait"] = {k: waited[k] for k in ("timed_out", "elapsed_s", "polls")}
        if waited["timed_out"] or not waited["last"]:
            record["cause"] = f"no enabled {label} item appeared in an open menu"
            return record
        record["menu"], chosen, root = waited["last"]
        if root is None:
            record["cause"] = "the Send popup owner is ambiguous"
            return record
        if len(chosen) != 1:
            record["cause"] = f"the {label} title is not unique; a pick would be a guess"
            return record
        roots = _mixer_menus(ax, mixer)
        if (not roots or len(roots) != 1 or not ax.same(root, roots[0])
                or not ax.same(mixer, ax.element_at(mixer_path)["element"])):
            record["cause"] = "the Send popup or its Mixer changed during destination lookup"
            return record
        record["selected"] = chosen[0]["title"]
        record["select_status"] = ax.perform(chosen[0]["element"], "AXPress")
    finally:
        if pressed:
            try:
                settled = screen.settle_to_clean(timeout_s=8.0, max_escapes=0, pid=pid)
                record["settle"] = settled
                if (settled.get("final") or {}).get("dirt") != []:
                    record["cause"] = (record.get("cause") or
                                       "measured menu cleanup did not reach a clean screen")
            except Exception as exc:  # noqa: BLE001 - cleanup failure is an unreadable record
                record["settle"] = {"raised": repr(exc)}
                record["cause"] = (record.get("cause") or
                                   "measured menu cleanup could not be read")
    return record


def _occupied_strips(run):
    observation = (run or {}).get("observation") or {}
    return [index for index, strip in enumerate(observation.get("strips") or [])
            if any(send["occupied"] for send in strip["sends"])]


def routing_slots_control(lproj, server, spec):
    """Known input label and one chosen send, read by the probe; then reset and read again."""
    strip = spec["input_strip"]
    record = {"strip": strip, "input_label": input_label(lproj),
              "pre": probes.run("routing_slots_ax", {"lproj": lproj})}
    record["select"] = select_send_bus(lproj, strip)
    waited = obs.wait_until(lambda: probes.run("routing_slots_ax", {"lproj": lproj}), SEND_WAIT_S,
                            interval_s=0.5, done=lambda run: _occupied_strips(run) == [strip])
    record["post"] = waited["last"]
    record["post_wait"] = {k: waited[k] for k in ("timed_out", "elapsed_s", "polls")}
    record["reset"] = fixture.reset(spec["name"], lproj)
    record["after"] = probes.run("routing_slots_ax", {"lproj": lproj})
    return record


# ---------------------------------------------------------------------------------------------
# undo_entry_ax
# ---------------------------------------------------------------------------------------------

def undo_entry_control(lproj, server, spec):
    """A different verified mutation moves the Cmd-Z row; then restore the track flag."""
    record = {"pre": probes.run("undo_entry_ax", {"lproj": lproj})}
    record["set"] = set_track_flag(server, lproj, spec, "mute", 1)
    record["post"] = probes.run("undo_entry_ax", {"lproj": lproj})
    record["unset"] = set_track_flag(server, lproj, spec, "mute", 0)
    record["after"] = probes.run("undo_entry_ax", {"lproj": lproj})
    return record


CONTROLS = {
    "track_flags_ax": track_flags_control,
    "routing_slots_ax": routing_slots_control,
    "undo_entry_ax": undo_entry_control,
}


def drive(name, lproj, server):
    """Run the named probe's positive control on its fixture. Raw record."""
    probe = probes.REGISTRY[name]
    spec = fixture.spec(probe["positive_control"]["fixture"])
    started = obs.now()
    record = CONTROLS[name](lproj, server, spec)
    return {"probe": name, "fixture": spec["name"], "lproj": lproj, "t": started,
            "elapsed_s": obs.now() - started, "control": record}
