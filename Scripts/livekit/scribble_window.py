"""Compare three MCU windows to a controlled AX fixture. This grants no write authority."""

import re
from datetime import datetime


_TRACK_REF = re.compile(r"trk_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")


def connected_upper_row(state):
    """The cached display can outlive the MCU connection that supplied it."""
    return state.get("upperRow") if state.get("isConnected") is True else None


def _track_identity(rows):
    # An AX row index can be reused. Keep each selection bit with its session reference.
    identity = []
    seen = set()
    for row in rows:
        ref, selected = row.get("track_ref"), row.get("isSelected")
        if (not isinstance(ref, str) or not _TRACK_REF.fullmatch(ref)
                or ref.lower() in seen or type(selected) is not bool):
            return None
        seen.add(ref.lower())
        identity.append((ref, selected))
    return identity


def track_names(driver):
    """Keep the exposed AX rows separate from evidence that this poll actually read them."""
    receipt = driver.tool("logic_system", "refresh_cache") or {}
    tracks = driver.resource("logic://tracks") or {}
    if not isinstance(receipt, dict):
        receipt = {}
    if not isinstance(tracks, dict):
        tracks = {}
    data = tracks.get("data")
    sections = receipt.get("changed_sections")
    valid = isinstance(data, list) and all(
        isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("name"), str) for row in data)
    rows = sorted(data, key=lambda row: row["id"]) if valid else []
    fresh = (valid and receipt.get("operation") == "system.refresh_cache"
             and receipt.get("source") == "ax_fallback_poller" and receipt.get("refreshed") is True
             and isinstance(sections, list) and "tracks" in sections
             and tracks.get("source") == "ax_live" and tracks.get("readable") is True
             and tracks.get("ax_occluded") is False and tracks.get("reason") == "track_population_not_verified"
             and not tracks.get("collapsed_stacks"))
    return {"readable": tracks.get("readable"), "source": tracks.get("source"), "fresh": fresh,
            "fetched_at": tracks.get("fetched_at"), "project_epoch": tracks.get("project_epoch"),
            "identity": _track_identity(rows),
            "ids": [row["id"] for row in rows], "names": [row["name"] for row in rows]}


def _snapshot_time(census):
    try:
        return datetime.strptime(census.get("fetched_at"), "%Y-%m-%dT%H:%M:%S.%fZ")
    except (TypeError, ValueError):
        return None


def _direct_redraw(move, expected):
    # These disjoint eight-name windows need one press per step and no ambiguity probe.
    steps = len(expected)
    counts = {"banks_requested": steps, "banks_moved": steps, "bank_presses_sent": steps,
              "bank_steps_disambiguated": 0}
    writes = move.get("upper_row_writes_observed")
    return (move.get("operation") == "mixer.bank" and move.get("channel") == "MCU"
            and move.get("verified") is True and move.get("verify_source") == "mcu_lcd_upper_row"
            and move.get("bank_probe_unresolved") is False
            and all(type(move.get(key)) is int and move[key] == count for key, count in counts.items())
            and type(writes) is int and writes >= steps
            and move.get("step_windows") == expected and move.get("requested_step_windows") == expected)


def compare_windows(before, moves, after, held):
    """Require all 24 exact names on both legs, without trusting bank bookkeeping."""
    names = before["names"]
    first, last = _snapshot_time(before), _snapshot_time(after)
    ids = list(range(len(names)))
    if (not first or not last or last <= first or before.get("project_epoch") != after.get("project_epoch")
            or not before.get("identity") or before["identity"] != after.get("identity")
            or any(c.get("fresh") is not True or c.get("readable") is not True or c.get("source") != "ax_live"
                   or c.get("ids") != ids or c.get("names") != names for c in (before, after))):
        return "unstable_census"
    if len(names) < 24 or not all(isinstance(name, str) and name for name in names):
        return "unsupported_fixture"
    if len({name[:6] for name in names}) != len(names):
        return "ambiguous_prefix"
    # Logic may drop internal letters. No abbreviation algorithm proves an AX name.
    if not all(name.isascii() and name.isalnum() and len(name) == 6 for name in names):
        return "unsupported_fixture"
    windows = ["".join(name + " " for name in names[i:i + 8]) for i in (0, 8, 16)]
    # The final two-press walk must retrace both outward windows in order.
    paths = [(0, 1), (1, 2), (2, 1), (1, 0), (0, 1, 2)]
    if len(moves) != len(paths):
        return "window_mismatch"
    if len(held) != len(paths):
        return "unstable_window"
    for move, path, observed in zip(moves, paths, held):
        start, end = path[0], path[-1]
        if (move.get("state") != "A" or move.get("direction") != ("right" if end > start else "left")
                or move.get("window_before") != windows[start] or move.get("window_after") != windows[end]
                or not _direct_redraw(move, [windows[i] for i in path[1:]])
                or move.get("strips") != names[end * 8:end * 8 + 8]):
            return "window_mismatch"
        if observed != [windows[end]]:
            return "unstable_window"
    return "exact_three_window_round_trip"
