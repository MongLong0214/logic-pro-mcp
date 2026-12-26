"""The probes Scripts/verify/probes.py declares, implemented (ADR-027 P0b-2).

    track_armed(ctx, index)  the verifier's own AX walk, live/probes.py track_flags_ax, whose labels
    track_muted(ctx, index)  come from Apple's rows (D1), not the product's logic://tracks: a product
    armed_set(ctx)           label defect would read wrong on both sides. The walk is kept as a
                             sidecar and the reading cites it by `walk_sha256`.
    mcu_upper_row(ctx)       logic://mcu/state, the PRODUCT's reading of the Mackie Control LCD:
                             nothing else reads the LCD. The resource text is embedded whole.

Each is a pure function of what was read (`*_of`) behind a live reader, so the self-test judges the
pure part over walks recorded live (live/tests/samples/). A probe that cannot read raises
`Unreadable` saying why, which probes.run turns into probes.ProbeUnreadable; it never returns a
default in place of a reading. From Scripts/verify it imports only evidence_doc, whose `loads` is
the one parse every reading goes through (a stdlib-only module, so loading this from the engine's
registry loads no more of the verifier).

AX row order is taken as the track index (R5). It holds on the declared fixture, so a walk that
reads another track count than the fixture declares (a folder, a hidden track, a half-drawn rail) is
unreadable, never read as the tracks it happens to show.
"""

import json
import re
from datetime import datetime

import evidence_doc as E

from . import controls, fixture
from . import locale as live_locale
from . import probes as live_probes

MUTE_FLAG = live_probes.FLAGS[1]
MCU_STATE = "logic://mcu/state"
MIXER_STATE = "logic://mixer"
# The refresh receipt uses the resource path component as its section token.
# Derive it from the protocol URI so a protocol comparison cannot be mistaken
# for a localized Logic UI label by the live-harness literal guard.
MIXER_SECTION = MIXER_STATE.partition("://")[2]
# RoutingGraph's repository-owned wire enum, not a localized Logic UI label.
PRODUCT_SEND_EDGE_KIND = "send"
MAX_MIXER_CACHE_AGE_S = 1.0
#: How long mcu_upper_row waits for the resource.
READ_S = 10.0


class Unreadable(Exception):
    """The probe could not read; the message says why."""


def _text(value) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True)


# ---------------------------------------------------------------------------------------------
# what a walk and a resource text say
# ---------------------------------------------------------------------------------------------

def _rows(flags: dict, declared: int):
    """(rows, why): one track_flags_ax output's per-track rows, and why they cannot be taken as
    the declared fixture's tracks (None when they can)."""
    if flags.get("refused"):
        return None, f"track_flags_ax refused its args: {flags['refused']}"
    observation = flags.get("observation") or {}
    if not observation.get("readable"):
        return None, f"track_flags_ax did not read: {observation.get('cause') or 'no cause given'}"
    if observation.get("track_count") != declared:
        return None, (f"the walk read {observation.get('track_count')} tracks and the fixture "
                      f"declares {declared}, so its row order is not the track index")
    return observation["tracks"], None


def _armed(row: dict):
    """(armed, why) for one track row: its one Record Enable checkbox read 0 or 1, or why not."""
    matched = row["matches"]["arm"]
    if matched != 1 or "arm" in row["value_errors"] or row["arm"] not in (0, 1):
        return None, (f"track {row['index']}: Record Enable matched {matched} checkbox(es), "
                      f"value {row['arm']!r}, read error {row['value_errors'].get('arm')!r}")
    return row["arm"] == 1, None


def _muted(row: dict):
    """(muted, why) for one track row: its one Mute checkbox read 0 or 1, or why not."""
    matched = row["matches"][MUTE_FLAG]
    if matched != 1 or MUTE_FLAG in row["value_errors"] or row[MUTE_FLAG] not in (0, 1):
        return None, (f"track {row['index']}: Mute matched {matched} checkbox(es), "
                      f"value {row[MUTE_FLAG]!r}, "
                      f"read error {row['value_errors'].get(MUTE_FLAG)!r}")
    return row[MUTE_FLAG] == 1, None


def track_armed_of(flags: dict, declared: int, index: int) -> dict:
    rows, why = _rows(flags, declared)
    if why is None and not 0 <= index < len(rows):
        why = f"track {index} is not among the {len(rows)} tracks read"
    armed, why = (None, why) if why else _armed(rows[index])
    if why:
        raise Unreadable(f"track_armed: {why}")
    return {"track": index, "armed": armed, "name": rows[index]["name"]}


def track_muted_of(flags: dict, declared: int, index: int) -> dict:
    rows, why = _rows(flags, declared)
    if why is None and not 0 <= index < len(rows):
        why = f"track {index} is not among the {len(rows)} tracks read"
    muted, why = (None, why) if why else _muted(rows[index])
    if why:
        raise Unreadable(f"track_muted: {why}")
    return {"track": index, "muted": muted, "name": rows[index]["name"]}


def armed_set_of(flags: dict, declared: int) -> dict:
    rows, why = _rows(flags, declared)
    read = [] if why else [_armed(row) for row in rows]
    why = why or next((w for _, w in read if w), None)
    if why:
        raise Unreadable(f"armed_set: {why}")
    return {"armed": [row["index"] for row, (armed, _) in zip(rows, read) if armed]}


def upper_row_of(text: str) -> dict:
    """display.upperRow of one logic://mcu/state text: {"readable": True, "value": row}, or
    {"readable": False, "cause": why}. The fixture gate reads the row through this too."""
    try:
        state = E.loads(text)
    except ValueError as exc:
        return {"readable": False, "cause": f"{MCU_STATE} is not JSON: {exc}"}
    display = state.get("display") if isinstance(state, dict) else None
    row = display.get("upperRow") if isinstance(display, dict) else None
    if not isinstance(row, str):
        return {"readable": False, "cause": f"{MCU_STATE} has no display.upperRow string"}
    return {"readable": True, "value": row}


def mcu_upper_row_of(text: str) -> dict:
    row = upper_row_of(text)
    if not row["readable"]:
        raise Unreadable(f"mcu_upper_row: {row['cause']}")
    return {"upper_row": row["value"], "resource_text": text}


def undo_entry_of(run: dict) -> dict:
    observation = (run or {}).get("observation") or {}
    if not observation.get("readable"):
        raise Unreadable(f"undo_entry: {observation.get('cause') or 'the Edit menu did not read'}")
    title, enabled = observation.get("title"), observation.get("enabled")
    if not isinstance(title, str) or not title or not isinstance(enabled, bool):
        raise Unreadable("undo_entry: the Cmd-Z title or enabled state is malformed")
    return {"title": title, "enabled": enabled, "shortcut": "cmd+z"}


# ---------------------------------------------------------------------------------------------
# the live readers: ctx is the runner's (lproj, decl, session, life)
# ---------------------------------------------------------------------------------------------

def _walk(ctx: dict):
    """(one track_flags_ax output, its sidecar's sha256, the fixture's declared track count)."""
    fx = fixture.FIXTURES[ctx["decl"]["live"]]
    flags = live_probes.run("track_flags_ax", {"lproj": ctx["lproj"], "fixture": fx["path"]})
    data = json.dumps(flags, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    return flags, ctx["life"].sidecar(data), fx["track_count"]


def track_armed(ctx: dict, index: int) -> str:
    flags, sha, declared = _walk(ctx)
    return _text({**track_armed_of(flags, declared, index), "walk_sha256": sha})


def track_muted(ctx: dict, index: int) -> str:
    flags, sha, declared = _walk(ctx)
    return _text({**track_muted_of(flags, declared, index), "walk_sha256": sha})


def armed_set(ctx: dict) -> str:
    flags, sha, declared = _walk(ctx)
    return _text({**armed_set_of(flags, declared), "walk_sha256": sha})


def mcu_upper_row(ctx: dict) -> str:
    session = ctx.get("session")
    if session is None:
        raise Unreadable(f"mcu_upper_row: no server is running to read {MCU_STATE}")
    try:
        text = session.read(MCU_STATE, READ_S)
    except Exception as exc:  # noqa: BLE001 - any failed read is this probe's unreadable
        raise Unreadable(f"mcu_upper_row: {exc}") from exc
    return _text(mcu_upper_row_of(text))


def undo_entry(ctx: dict) -> str:
    run = live_probes.run("undo_entry_ax", {"lproj": ctx["lproj"]})
    data = json.dumps(run, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    return _text({**undo_entry_of(run), "walk_sha256": ctx["life"].sidecar(data)})


# ---------------------------------------------------------------------------------------------
# #291 routing pilot
# ---------------------------------------------------------------------------------------------

ROUTING_ROWS = {
    "input": ("Input", "strings:MAMixer"),
    "stereo_output": ("Stereo Output", "strings:Logic"),
    "stereo_out": ("Stereo Out", "strings:Logic"),
    "no_output": ("No Output", "strings:MAMixer"),
    "bus": ("Bus", "strings:Logic"),
    # The runtime physical pair is built from the Mixer's Output row. In German this is
    # `Ausgang`; Logic.framework's historical Output#mix row is `Output` and is not substituted.
    "physical_output": ("Output", "strings:MAMixer"),
}


def _routing_rows(lproj: str) -> dict:
    rows = {name: live_locale.apple_row(lproj, key, source=source)
            for name, (key, source) in ROUTING_ROWS.items()}
    unread = [name for name, row in rows.items() if not row.get("readable")]
    if unread:
        raise Unreadable(f"routing_slots: Apple's rows did not read: {', '.join(unread)}")
    return {name: row["value"] for name, row in rows.items()}


def _assignment(label: str, rows: dict) -> dict:
    if label == rows["stereo_output"] or label == rows.get("stereo_out"):
        return {"kind": "stereo_output"}
    if label == rows["no_output"]:
        return {"kind": "no_output"}
    bus = re.fullmatch(re.escape(rows["bus"]) + r"\s*([0-9]+)", label, re.IGNORECASE)
    if bus and int(bus.group(1)) > 0:
        return {"kind": "bus", "number": int(bus.group(1))}
    physical = re.fullmatch(
        re.escape(rows["physical_output"]) + r"\s*([0-9]+)\s*-\s*([0-9]+)",
        label, re.IGNORECASE)
    if physical:
        first, last = int(physical.group(1)), int(physical.group(2))
        if first > 0 and last > first:
            return {"kind": "physical", "ports": [first, last]}
    return {"kind": "unknown", "label": label}


def _input_assignment(label: str, rows: dict) -> dict:
    physical = re.fullmatch(re.escape(rows["input"]) + r"\s*([0-9]+)", label, re.IGNORECASE)
    if physical and int(physical.group(1)) > 0:
        return {"kind": "physical", "ports": [int(physical.group(1))]}
    bus = re.fullmatch(re.escape(rows["bus"]) + r"\s*([0-9]+)", label, re.IGNORECASE)
    if bus and int(bus.group(1)) > 0:
        return {"kind": "bus", "number": int(bus.group(1))}
    return {"kind": "unknown", "label": label}


def routing_slots_of(run: dict, rows: dict) -> dict:
    """The compact independent value acceptance rows consume from one routing_slots_ax walk."""
    observation = (run or {}).get("observation") or {}
    if observation.get("readable") is not True or observation.get("mixer_found") is not True:
        raise Unreadable("routing_slots: the Mixer was not read")
    failures = observation.get("read_failures")
    if type(failures) is not int or failures != 0:
        raise Unreadable(f"routing_slots: the Mixer walk has {failures!r} read failure(s)")
    strips = observation.get("strips")
    if not isinstance(strips, list) or not strips:
        raise Unreadable("routing_slots: the Mixer walk has no strip list")
    inputs, outputs, send_counts, occupied = [], [], [], []
    for index, strip in enumerate(strips):
        if not isinstance(strip, dict):
            raise Unreadable(f"routing_slots: strip {index} is not an object")
        if strip.get("knobs") != strip.get("knobs_attributed"):
            raise Unreadable(f"routing_slots: strip {index} has an unattributed Send knob")
        slots = strip.get("sends")
        if not isinstance(slots, list) or any(not isinstance(slot, dict)
                                               or not isinstance(slot.get("occupied"), bool)
                                               for slot in slots):
            raise Unreadable(f"routing_slots: strip {index}'s Send occupancy did not read")
        send_counts.append(len(slots))
        if any(slot["occupied"] for slot in slots):
            occupied.append(index)
        found_inputs = strip.get("inputs")
        if not isinstance(found_inputs, list) or len(found_inputs) > 1:
            raise Unreadable(f"routing_slots: strip {index} has no exact input-slot cardinality")
        if not found_inputs:
            inputs.append(None)
        else:
            label = (found_inputs[0].get("description")
                     if isinstance(found_inputs[0], dict) else None)
            if not isinstance(label, str) or not label:
                raise Unreadable(f"routing_slots: strip {index}'s input description did not read")
            inputs.append(_input_assignment(label, rows))
        found = strip.get("outputs")
        if not isinstance(found, list) or len(found) > 1:
            raise Unreadable(f"routing_slots: strip {index} has no exact output-slot cardinality")
        if not found:
            outputs.append(None)
            continue
        label = found[0].get("description") if isinstance(found[0], dict) else None
        if not isinstance(label, str) or not label:
            raise Unreadable(f"routing_slots: strip {index}'s output description did not read")
        outputs.append(_assignment(label, rows))
    return {"strip_count": len(strips), "occupied_strips": occupied,
            "send_counts": send_counts, "inputs": inputs, "outputs": outputs}


def mixer_visible_of(run: dict) -> dict:
    """Read visibility without treating an incomplete AX search as an absent Mixer."""
    observation = (run or {}).get("observation") or {}
    if not observation.get("readable") or not isinstance(observation.get("mixer_found"), bool):
        raise Unreadable("mixer_visible: the Mixer search did not read")
    if observation["mixer_found"]:
        return {"visible": True}
    walk = ((observation.get("raw") or {}).get("walk") or {})
    tree = walk.get("value")
    if not walk.get("readable") or not isinstance(tree, dict) or not isinstance(tree.get("nodes"), list):
        raise Unreadable("mixer_visible: absence requires a complete walk")
    failures = tree.get("children_read_failures")
    frontier = tree.get("frontier_truncations")
    if not isinstance(failures, list) or not isinstance(frontier, list):
        raise Unreadable("mixer_visible: absence requires a complete walk")
    if failures:
        raise Unreadable("mixer_visible: absence has a child-read failure")
    if frontier:
        raise Unreadable("mixer_visible: absence has an unvisited depth cutoff")
    if any(not isinstance(node, dict) or node.get("read_errors")
           for node in tree["nodes"]):
        raise Unreadable("mixer_visible: absence has a node-read failure")
    return {"visible": False}


def _mixer_body(text: str) -> dict:
    try:
        body = E.loads(text)
    except ValueError as exc:
        raise Unreadable(f"routing_slots: {MIXER_STATE} is not JSON: {exc}") from exc
    if not isinstance(body, dict):
        raise Unreadable(f"routing_slots: {MIXER_STATE} is not a JSON object")
    return body


def _fetched_at(body: dict, phase: str, allow_uninitialized: bool = False):
    if "fetched_at" not in body:
        raise Unreadable(f"routing_slots: {phase} logic://mixer has no fetched_at field")
    value = body["fetched_at"]
    if value is None and allow_uninitialized:
        return None
    if not isinstance(value, str):
        raise Unreadable(f"routing_slots: {phase} logic://mixer has no fetched_at timestamp")
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as exc:
        raise Unreadable(f"routing_slots: {phase} logic://mixer fetched_at is malformed: {value!r}") from exc
    if parsed.tzinfo is None or parsed.utcoffset() is None:
        raise Unreadable(f"routing_slots: {phase} logic://mixer fetched_at has no timezone: {value!r}")
    return parsed


def _product_routing(body: dict, rows: dict) -> dict:
    strips = body.get("strips")
    if not isinstance(strips, list) or not strips:
        raise Unreadable("routing_slots: logic://mixer has no strip array")
    inputs, outputs, send_counts, occupied = [], [], [], []
    states_allowed = {"observed_empty", "occupied_unknown_destination", "occupied_known_destination"}
    for index, strip in enumerate(strips):
        if (not isinstance(strip, dict) or type(strip.get("trackIndex")) is not int
                or strip["trackIndex"] != index):
            raise Unreadable(f"routing_slots: logic://mixer strip {index} has no matching trackIndex")
        slots = strip.get("send_slots")
        if not isinstance(slots, list):
            raise Unreadable(f"routing_slots: logic://mixer strip {index} has no send_slots array")
        states = []
        for ordinal, slot in enumerate(slots):
            if (not isinstance(slot, dict) or type(slot.get("ordinal")) is not int
                    or slot["ordinal"] != ordinal or not isinstance(slot.get("state"), str)
                    or slot.get("state") not in states_allowed):
                raise Unreadable(f"routing_slots: logic://mixer strip {index} has an unreadable send slot")
            # A raw AX poll has no checked menu witness. A display can accompany occupancy
            # without establishing an endpoint, even when the graph contains no Send edge.
            if (slot["state"] == "occupied_known_destination"
                    or slot.get("checked_destination") is not None
                    or slot.get("destination_source") is not None):
                raise Unreadable(
                    f"routing_slots: strip {index} Send {ordinal} claims a destination witness")
            states.append(slot["state"])
        send_counts.append(len(slots))
        if "occupied_unknown_destination" in states:
            occupied.append(index)
        input_label = strip.get("input")
        input_observation = strip.get("input_observation")
        if not isinstance(input_observation, dict):
            raise Unreadable(
                f"routing_slots: logic://mixer strip {index} has no input observation")
        input_state = input_observation.get("state")
        input_source = input_observation.get("source")
        if input_state == "no_slot" and input_label is None and input_source is None:
            inputs.append(None)
        elif (input_state == "observed_source" and isinstance(input_label, str)
              and input_label and input_source == input_label):
            inputs.append(_input_assignment(input_label, rows))
        else:
            raise Unreadable(
                f"routing_slots: logic://mixer strip {index}'s input observation is unreadable or inconsistent")
        output_label = strip.get("output")
        output_observation = strip.get("output_observation")
        if not isinstance(output_observation, dict):
            raise Unreadable(
                f"routing_slots: logic://mixer strip {index} has no output observation")
        output_state = output_observation.get("state")
        output_destination = output_observation.get("destination")
        if (output_state == "observed_destination" and isinstance(output_label, str)
                and output_label and output_destination == output_label):
            outputs.append(_assignment(output_label, rows))
        elif output_state == "no_slot" and output_label is None and output_destination is None:
            outputs.append(None)
        else:
            raise Unreadable(
                f"routing_slots: logic://mixer strip {index}'s output observation is unreadable or inconsistent")
    return {"strip_count": len(strips), "occupied_strips": occupied,
            "send_counts": send_counts, "inputs": inputs, "outputs": outputs}


def _product_state(text: str, rows: dict) -> tuple:
    body = _mixer_body(text)
    graph = body.get("routing_graph") if isinstance(body, dict) else None
    edges = graph.get("edges") if isinstance(graph, dict) else None
    if not isinstance(edges, list) or any(not isinstance(edge, dict) for edge in edges):
        raise Unreadable("routing_slots: logic://mixer has no routing_graph.edges array")
    source, age = body.get("data_source"), body.get("cache_age_sec")
    if source != "ax_poll":
        raise Unreadable(f"routing_slots: logic://mixer data_source is {source!r}, not fresh ax_poll")
    if (not isinstance(age, (int, float)) or isinstance(age, bool)
            or age < 0 or age > MAX_MIXER_CACHE_AGE_S):
        raise Unreadable(f"routing_slots: logic://mixer cache_age_sec is not fresh: {age!r}")
    return (body, _product_routing(body, rows), edges,
            [edge for edge in edges if edge.get("kind") == PRODUCT_SEND_EDGE_KIND])


def routing_slots(ctx: dict) -> str:
    run = live_probes.run("routing_slots_ax", {"lproj": ctx["lproj"]})
    rows = _routing_rows(ctx["lproj"])
    independent = routing_slots_of(run, rows)
    data = json.dumps(run, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    walk_sha = ctx["life"].sidecar(data)
    session = ctx.get("session")
    if session is None:
        raise Unreadable("routing_slots: no server is running to read logic://mixer")
    try:
        before_text = session.read(MIXER_STATE, READ_S)
        before_body = _mixer_body(before_text)
        refresh = session.call_structured("logic_system", "refresh_cache", {}, READ_S)
        if not (isinstance(refresh, dict) and refresh.get("refreshed") is True
                and refresh.get("source") == "ax_fallback_poller"):
            raise Unreadable(f"routing_slots: refresh_cache did not complete a fresh AX poll: "
                             f"{refresh!r}")
        changed_sections = refresh.get("changed_sections")
        if (not isinstance(changed_sections, list)
                or any(not isinstance(section, str) for section in changed_sections)
                or MIXER_SECTION not in changed_sections):
            raise Unreadable(
                "routing_slots: refresh_cache's requested cycle did not write the Mixer section: "
                f"{refresh!r}")
        mixer_text = session.read(MIXER_STATE, READ_S)
    except Unreadable:
        raise
    except Exception as exc:  # noqa: BLE001 - any failed read makes the probe unreadable
        raise Unreadable(f"routing_slots: refresh_cache or logic://mixer did not read: {exc}") from exc
    before_sha = ctx["life"].sidecar(before_text.encode("utf-8"))
    mixer_sha = ctx["life"].sidecar(mixer_text.encode("utf-8"))
    product_body, product_routing, product_edges, send_edges = _product_state(mixer_text, rows)
    after_fetched = _fetched_at(product_body, "after")
    before_fetched = _fetched_at(before_body, "before", allow_uninitialized=True)
    if before_fetched is not None and after_fetched <= before_fetched:
        raise Unreadable("routing_slots: refresh_cache did not advance the Mixer fetched_at timestamp "
                         f"(before sha256 {before_sha}, after sha256 {mixer_sha})")
    # The compact fixture fingerprint records only strip totals. Compare the validated
    # ordered slots too, before discarding their positions from the probe result.
    ax_slots = [[slot["occupied"] for slot in strip["sends"]]
                for strip in run["observation"]["strips"]]
    product_slots = [[slot["state"] != "observed_empty" for slot in strip["send_slots"]]
                     for strip in product_body["strips"]]
    if product_routing != independent or product_slots != ax_slots:
        raise Unreadable("routing_slots: fresh product Mixer topology differs from the independent "
                         f"AX walk (logic://mixer sha256 {mixer_sha})")
    if send_edges:
        raise Unreadable("routing_slots: the product published a Send source-edge although the "
                         "independent Mixer walk observed occupancy but no destination witness "
                         f"(logic://mixer sha256 {mixer_sha})")
    # Neither a physical input label nor an output display is a checked
    # assignment. The campaign has no Arrange Bus outputs, the only other
    # source of edges in an unqualified AX poll (RoutingGraphPublication).
    if product_edges:
        raise Unreadable("routing_slots: unexpected source-edge without a checked routing witness")
    occupied_slots = [[i, j] for i, slots in enumerate(ax_slots) for j, occupied in enumerate(slots) if occupied]
    return _text({**independent, "occupied_slots": occupied_slots,
                  "product_edges": product_edges, "product_send_edges": send_edges,
                  "mixer_before_sha256": before_sha, "mixer_sha256": mixer_sha,
                  "walk_sha256": walk_sha})


def mixer_visible(ctx: dict) -> str:
    run = live_probes.run("routing_slots_ax", {"lproj": ctx["lproj"]})
    data = json.dumps(run, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    return _text({**mixer_visible_of(run), "walk_sha256": ctx["life"].sidecar(data)})


def routing_send_assign(ctx: dict, strip: int) -> str:
    fx = fixture.FIXTURES[ctx["decl"]["live"]]
    if strip != fx.get("input_strip"):
        raise Unreadable(f"routing_send_assign: strip {strip} is not the fixture's declared input strip")
    record = controls.select_send_bus(ctx["lproj"], strip)
    selected = record.get("selected")
    # AXPress may answer kAXErrorCannotComplete even though the menu/effect appears. The raw
    # statuses stay in the sidecar; the next independent routing_slots wait is effect authority.
    if not isinstance(selected, str) or not selected or record.get("cause") is not None:
        raise Unreadable(f"routing_send_assign: the Send was not selected: {record.get('cause') or record!r}")
    data = json.dumps(record, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    return _text({"strip": strip, "selected": selected,
                  "record_sha256": ctx["life"].sidecar(data)})


def routing_send_assign_stereo(ctx: dict, strip: int) -> str:
    fx = fixture.FIXTURES[ctx["decl"]["live"]]
    if strip != fx.get("input_strip"):
        raise Unreadable(
            f"routing_send_assign_stereo: strip {strip} is not the fixture's declared input strip")
    record = controls.select_send_stereo(ctx["lproj"], strip)
    selected = record.get("selected")
    # The next independent routing_slots wait, not the AXPress status, establishes the effect.
    if not isinstance(selected, str) or not selected or record.get("cause") is not None:
        raise Unreadable(
            "routing_send_assign_stereo: the Send was not selected: "
            f"{record.get('cause') or record!r}")
    data = json.dumps(record, ensure_ascii=False, sort_keys=True, default=repr).encode("utf-8")
    return _text({"strip": strip, "selected": selected,
                  "record_sha256": ctx["life"].sidecar(data)})
