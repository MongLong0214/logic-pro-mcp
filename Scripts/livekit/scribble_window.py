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
    # Resource positions are part of the witness. Sorting by id would hide a
    # swap across the bank boundary before census_time checks the indices.
    rows = data if valid else []
    version = {key: tracks[key] for key in ("project_epoch", "section_revision") if key in tracks}
    fresh = (valid and receipt.get("operation") == "system.refresh_cache"
             and receipt.get("source") == "ax_fallback_poller" and receipt.get("refreshed") is True
             and isinstance(sections, list) and "tracks" in sections
             and tracks.get("source") == "ax_live" and tracks.get("readable") is True
             and tracks.get("ax_occluded") is False and tracks.get("reason") == "track_population_not_verified"
             and not tracks.get("collapsed_stacks")
             and all(row.get("placeholder", False) is False and row.get("stack_collapsed", False) is False
                     for row in rows))
    return {"readable": tracks.get("readable"), "source": tracks.get("source"), "fresh": fresh,
            "fetched_at": tracks.get("fetched_at"), **version,
            "identity": _track_identity(rows),
            "ids": [row["id"] for row in rows], "names": [row["name"] for row in rows]}


def verified_redraw(move, expected, *, probe_matches=None):
    """Match the requested path and account for every additional press in the LCD trace."""
    trace = move.get("step_windows")
    probes = move.get("bank_steps_disambiguated")
    writes = move.get("upper_row_writes_observed")
    if not isinstance(trace, list) or not expected or len(trace) > 3 * len(expected):
        return False
    counts = {"banks_requested": len(expected), "banks_moved": len(expected), "bank_presses_sent": len(trace)}
    if (move.get("operation") != "mixer.bank" or move.get("channel") != "MCU"
            or move.get("mcu_connected") is not True
            or move.get("verified") is not True or move.get("verify_source") != "mcu_lcd_upper_row"
            or move.get("bank_probe_unresolved") is not False
            or any(type(move.get(key)) is not int or move[key] != count for key, count in counts.items())
            or type(writes) is not int or writes < len(trace) or type(probes) is not int
            or move.get("requested_step_windows") != expected):
        return False
    if probe_matches is None or move.get("direction") != "right":
        return probes == 0 and trace == expected
    if not all(isinstance(row, str) and len(row) == 56 and row.strip() for row in trace):
        return False

    # A right step can probe one row farther and return. Only the final step
    # may settle by redrawing the same row at the edge of the mixer.
    cursors = {(0, 0)}
    for index, row in enumerate(expected):
        next_cursors = set()
        for pos, count in cursors:
            if pos >= len(trace) or trace[pos] != row:
                continue
            next_cursors.add((pos + 1, count))
            if pos + 1 >= len(trace):
                continue
            probe = trace[pos + 1]
            if index + 1 < len(expected) and probe != expected[index + 1]:
                continue
            if not probe_matches(row, probe):
                continue
            if probe == row and index == len(expected) - 1:
                next_cursors.add((pos + 2, count))
            elif probe != row and pos + 2 < len(trace) and trace[pos + 2] == row:
                next_cursors.add((pos + 3, count + 1))
        cursors = next_cursors
    return (len(trace), probes) in cursors


def census_time(census):
    """Return a timestamp only for a usable track observation."""
    # The versioned cache emits both counters together. Python otherwise
    # equates True and 1, including when comparing consecutive revisions.
    if "project_epoch" in census or "section_revision" in census:
        for key in ("project_epoch", "section_revision"):
            n = census.get(key)
            if type(n) is not int or not 0 <= n < 2**64:
                return None
    if (census.get("fresh") is not True or census.get("readable") is not True
            or census.get("source") != "ax_live" or not census.get("identity")
            or census.get("ids") != list(range(len(census["names"])))):
        return None
    try:
        return datetime.strptime(census.get("fetched_at"), "%Y-%m-%dT%H:%M:%S.%fZ")
    except (TypeError, ValueError):
        return None


def stable_census(before, after):
    """Require two fresh, ordered observations of the same tracks and selection."""
    first, last = census_time(before), census_time(after)
    return (first is not None and last is not None and last > first
            and before.get("project_epoch") == after.get("project_epoch")
            and (before.get("section_revision") is None or after["section_revision"] > before["section_revision"])
            and before["identity"] == after["identity"] and before["names"] == after["names"])


def compare_windows(before, moves, after, held):
    """Require all 24 exact names on both legs, without trusting bank bookkeeping."""
    names = before["names"]
    if not stable_census(before, after):
        return "unstable_census"
    if len(names) < 24 or not all(isinstance(name, str) and name for name in names):
        return "unsupported_fixture"
    if len({name[:6] for name in names}) != len(names):
        return "ambiguous_prefix"
    # Logic may drop internal letters. No abbreviation algorithm proves an AX name.
    if not all(name.isascii() and name.isalnum() and len(name) == 6 for name in names):
        return "unsupported_fixture"
    windows = ["".join(name + " " for name in names[i:i + 8]) for i in (0, 8, 16)]
    # Both walks must return through the same two independently observed windows.
    back = [(2, 1), (1, 0)]
    paths = [(0, 1), (1, 2), *back, (0, 1, 2), *back]
    if len(moves) != len(paths):
        return "window_mismatch"
    if len(held) != len(paths):
        return "unstable_window"
    for move, path, observed in zip(moves, paths, held):
        start, end = path[0], path[-1]
        if (move.get("state") != "A" or move.get("direction") != ("right" if end > start else "left")
                or move.get("window_before") != windows[start] or move.get("window_after") != windows[end]
                or not verified_redraw(move, [windows[i] for i in path[1:]])
                or move.get("strips") != names[end * 8:end * 8 + 8]):
            return "window_mismatch"
        if observed != [windows[end]]:
            return "unstable_window"
    return "exact_three_window_round_trip"
