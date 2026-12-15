"""Compare three MCU windows to a controlled AX fixture. This grants no write authority."""


def compare_windows(before, moves, after):
    """Require all 24 exact names on both legs, without trusting bank bookkeeping."""
    names = before["names"]
    if (before != after or before["readable"] is not True or before["source"] != "ax_live"
            or before["ids"] != list(range(len(names)))):
        return "unstable_census"
    if len(names) < 24 or not all(isinstance(name, str) and name for name in names):
        return "unsupported_fixture"
    if len({name[:6] for name in names}) != len(names):
        return "ambiguous_prefix"
    # Logic may drop internal letters. No abbreviation algorithm proves an AX name.
    if not all(name.isascii() and name.isalnum() and len(name) == 6 for name in names):
        return "unsupported_fixture"
    windows = ["".join(name + " " for name in names[i:i + 8]) for i in (0, 8, 16)]
    if len(moves) != 4:
        return "window_mismatch"
    for move, (start, end) in zip(moves, [(0, 1), (1, 2), (2, 1), (1, 0)]):
        if (move.get("state") != "A" or move.get("direction") != ("right" if end > start else "left")
                or move.get("window_before") != windows[start] or move.get("window_after") != windows[end]
                or move.get("requested_step_windows") != [windows[end]]
                or move.get("strips") != names[end * 8:end * 8 + 8]):
            return "window_mismatch"
    return "exact_three_window_round_trip"
