#!/usr/bin/env python3
"""Live proof that `logic_mixer bank` decides a bank move from the LCD upper row Logic redraws (#862).

Usage:  LPM_EVIDENCE_ROOT=/abs/path/outside/repo \
        python3 live_862_bank_answers_from_the_redrawn_upper_row.py <worktree> <full-40-char-head-sha> [binary]

`binary` defaults to `<worktree>/.build/release/LogicProMCP`. Pass a copy at a fresh path when the
build directory may be serving a stale image.

WHAT THE PRODUCT CLAIMS
-----------------------
The MCU protocol carries no bank offset. What Logic does send after a bank press is the eight
six-character names of the strips now under the surface, on the LCD upper row. So `mixer.bank`
answers State A only when a NEW upper row arrived after the press, went quiet, and differs from the
row it held before; an identical redraw is State B `noop_unobservable`, no redraw is State B
`echo_timeout`, and a server that never received an upper row refuses before sending anything.

WHAT THIS MEASURES
------------------
Each reply is read whole. The claim a reader needs is that State A is never granted to a press
whose window did not change, and that the one move with no window to reach -- left at bank 0 --
is not State A. Both are properties of the REPLY, so the reading is the replies themselves.

The independent witness is the track list Logic answers through Accessibility, which is not the
path the bank decision reads: after a move from bank 0 to bank 1, the eight LCD names must be
abbreviations of tracks 9-16 (the first letter, then letters of the name in order). The check
requires a unique match at tracks 17-24 after the second right press as well. The first 24 exposed
tracks all need nonblank names to witness both moves, so check them before pressing. Matching abbreviations
cannot establish physical strip identity.

Start with a configured surface on the first eight tracks. The initial row must uniquely match that exposed window before the walk.
It samples AX track references and selection at bank zero, after each measured move and after
restoration. If a track sample changes or an observed display loses the expected row, the walk
stops without sending further presses, including restoration. Changes between samples can still
escape detection.

It also watches the row after each reply. Measured 2026-09-26: a press sent without its release
leaves the button held in Logic, and held Bank Left and Bank Right auto-repeat against each other, so
the row kept flipping between two windows every ~30 ms for seconds after the reply. The poll that
decides the reply can land on either phase, so a flipping row has to be read directly.

WHAT THIS DOES NOT MEASURE
--------------------------
The count is checked once: count 2 from bank 0 must land on the window two single presses from bank
0 reached. Measured 2026-09-27: two presses sent back to back moved Logic one bank. Larger counts are
not driven. It does not bind a strip index to a channel; that is the rest of #862.
"""
import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evidence as E  # noqa: E402
from scribble_window import (  # noqa: E402
    census_time, compare_windows, connected_upper_row, stable_census, track_names, verified_redraw,
)


COVERS = [
    "Sources/LogicProMCP/Channels/MCUChannel.swift",
    "Sources/LogicProMCP/Dispatchers/MixerDispatcher.swift",
    "Sources/LogicProMCP/State/StateCache.swift",
]

WT = sys.argv[1] if len(sys.argv) > 1 else ""
HEAD = sys.argv[2] if len(sys.argv) > 2 else ""
if not WT or not HEAD:
    sys.exit(__doc__)

E.REPO = WT
E.BIN = sys.argv[3] if len(sys.argv) > 3 else f"{WT}/.build/release/LogicProMCP"
missing = E.have_tools()
if missing:
    sys.exit(f"cannot run: missing {missing}")

ev = E.Evidence(HEAD, os.environ["LPM_EVIDENCE_ROOT"], surface="non_ui")


def mcu_state(d):
    raw = d.resource("logic://mcu/state")
    if not isinstance(raw, dict):
        return {}
    conn, disp = raw.get("connection"), raw.get("display")
    if not isinstance(conn, dict) or not isinstance(disp, dict):
        return {}
    return {
        "isConnected": conn.get("isConnected"),
        "registeredAsDevice": conn.get("registeredAsDevice"),
        "upperRow": disp.get("upperRow"),
    }


def stop_walk(label, reason, *, started):
    # A changed project or a selection-induced re-bank makes even a left
    # press unsafe. Do not claim restoration or chase the original window.
    if started:
        ev.restored("862/window-back-at-bank-0", False, f"{label}: {reason}")
    ev.note("862/exact-scribble-windows", {
        "comparison": reason, "stopped_at": label, "walk_started": started,
    })
    d.close()
    print(json.dumps(ev.write(), indent=1))
    sys.exit(1)


def bank(d, label, params):
    body = d.tool("logic_mixer", "bank", params)
    if not isinstance(body, dict):
        stop_walk(label, "window_mismatch", started=True)
    ev.note(f"862/{label}", body)
    rows = row_changes_after(d)
    ev.note(f"862/{label}/observed-rows", rows)
    if rows != [body.get("window_after")]:
        stop_walk(label, "unstable_window", started=True)
    return body, rows


def row_changes_after(d, seconds=1.5, interval=0.02):
    """Record changes in order. A missed observation is a gap, like a disconnect."""
    seen = []
    previous = time.monotonic()
    deadline = previous + seconds
    while previous < deadline:
        row = connected_upper_row(mcu_state(d))
        now = time.monotonic()
        # Logic was observed alternating rows every 30 ms. A delayed RPC
        # can consume the entire watch period without sampling either change.
        if now - previous >= 0.030:
            ev.note("862/lcd-poll-gap", {"seconds": now - previous})
            seen.append(None)
        previous = now
        if not seen or seen[-1] != row:
            seen.append(row)
        if now < deadline:
            time.sleep(interval)
    return seen


def squash(text):
    return "".join((text or "").split()).lower()


def abbreviates(cell, name):
    """Whether `cell` is `name` with letters dropped: same first letter, the rest in order.

    Measured 2026-09-27: Logic squeezes a name into six characters by dropping letters, not by
    cutting it -- "Deluxe Classic" is `DelCls`, "Studio Grand" is `StdGrn`. A prefix test misses
    every one of those.
    """
    c, n = squash(cell), squash(name)
    if not c or not n or c[0] != n[0]:
        return False
    rest = iter(n[1:])
    return all(ch in rest for ch in c[1:])


def matching_offsets(lcd, names, row):
    """Check every possible start, including a final bank shifted fewer than eight slots."""
    if not isinstance(lcd, list) or len(lcd) != 8 or not all(isinstance(c, str) and c.strip() for c in lcd):
        return []
    # Mirror the eight seven-character fields in MCUChannel.bankWindowStrips.
    if not isinstance(row, str) or len(row) != 56 or lcd != [row[i:i+7].rstrip(" ") for i in range(0, 56, 7)]:
        return []
    return [start for start in range(len(names) - 7)
            if all(abbreviates(cell, names[start + i]) for i, cell in enumerate(lcd))]


d = E.Driver()
# Logic answers the device query within a second on a bound surface; the extra time is for the
# LCD, meter and fader burst that follows it.
time.sleep(8)

start = mcu_state(d)
ev.note("862/mcu-state-at-start", start)

# A handshake can finish between this read and a refusal probe. The probe
# could then move an unidentified bank. Leave setup to the fixture owner.
initial = connected_upper_row(start)
if not isinstance(initial, str) or len(initial) != 56 or not initial.strip():
    stop_walk("entry", "starting_window_unresolved", started=False)

census = track_names(d)
ev.note("862/track-census", {"readable": census["readable"], "source": census["source"],
                             "fresh": census["fresh"], "fetched_at": census["fetched_at"],
                             "count": len(census["names"])})
names = census["names"]


# Check the independent track read and the connected display after each
# refresh, before any further bank request, including the return walk.
observations = [census]


def sample_tracks(label, expected_row, *, started=True):
    current = track_names(d)
    unchanged = stable_census(observations[-1], current)
    ev.note(f"862/census/{label}", {"fetched_at": current["fetched_at"], "stable": unchanged})
    if not unchanged:
        stop_walk(label, "unstable_census", started=started)
    if (not isinstance(expected_row, str) or len(expected_row) != 56 or not expected_row.strip()
            or connected_upper_row(mcu_state(d)) != expected_row):
        stop_walk(label, "unstable_window", started=started)
    observations.append(current)
    return current


# Walking left from an arbitrary starting bank would lose the original window.
cells = [initial[i:i+7].rstrip(" ") for i in range(0, 56, 7)]
if (census_time(census) is None or len(names) < 24 or not all(name.strip() for name in names[:24])
        or matching_offsets(cells, names, initial) != [0] or row_changes_after(d) != [initial]):
    stop_walk("entry", "starting_window_unresolved", started=False)
sample_tracks("after-entry-watch", initial, started=False)


def unchanged_left_edge(receipt):
    writes = receipt.get("upper_row_writes_observed")
    counts = {"banks_requested": 1, "bank_presses_sent": 1, "banks_moved": 0, "bank_steps_disambiguated": 0}
    return (receipt.get("operation") == "mixer.bank" and receipt.get("channel") == "MCU"
            and receipt.get("mcu_connected") is True
            and receipt.get("direction") == "left" and receipt.get("state") == "B"
            and receipt.get("reason") == "noop_unobservable" and receipt.get("verified") is False
            and receipt.get("verify_source") == "mcu_lcd_upper_row"
            and receipt.get("bank_probe_unresolved") is False
            and all(type(receipt.get(k)) is int and receipt[k] == v for k, v in counts.items())
            and type(writes) is int and writes > 0
            and receipt.get("window_before") == receipt.get("window_after") == initial
            and receipt.get("step_windows") == receipt.get("requested_step_windows") == [initial])


def confirm_starting_edge(label):
    # A later matching snapshot cannot rule out an intervening redraw.
    receipt, _ = bank(d, label, {"direction": "left"})
    if not unchanged_left_edge(receipt):
        stop_walk(label, "starting_edge_unverified", started=True)
    sample_tracks(label, initial)
    return receipt


def right_probe_matches(row, probe):
    """A probe goes one bank farther, then returns unless already at the edge."""
    def offsets(window):
        cells = [window[i:i+7].rstrip(" ") for i in range(0, 56, 7)]
        return matching_offsets(cells, names, window)

    origin = offsets(row)
    if origin == [8]:
        # The fixture must expose at least three complete windows.
        return offsets(probe) == [16]
    if origin != [16]:
        return False
    if probe == row:
        return True
    # A final bank may shift fewer than eight slots.
    matches = offsets(probe)
    return len(matches) == 1 and 16 < matches[0] <= 24


def checked_move(label, direction, previous, *, expected=None):
    """Do not continue from a receipt that contradicts the last held display."""
    count = len(expected) if expected is not None else 1
    params = {"direction": direction}
    if count != 1:
        params["count"] = count
    move, rows = bank(d, label, params)
    steps = move.get("requested_step_windows")
    end = move.get("window_after")
    if (move.get("state") != "A" or move.get("direction") != direction
            or move.get("window_before") != previous
            or not isinstance(steps, list) or len(steps) != count
            or (expected is not None and steps != expected)
            or not all(isinstance(row, str) and len(row) == 56 and row.strip() for row in steps)
            or len(set([previous, *steps])) != count + 1 or steps[-1] != end
            or not verified_redraw(move, steps, probe_matches=right_probe_matches)
            or move.get("strips") != [end[i:i+7].rstrip(" ") for i in range(0, 56, 7)]):
        stop_walk(label, "window_mismatch", started=True)
    sample_tracks(label, end)
    return move, rows


first_left = confirm_starting_edge("walk-left-0")
walk = [first_left.get("state")]
edge_left = confirm_starting_edge("left-at-bank-0")
right1, held = checked_move("right-from-bank-0", "right", initial)
ev.check("862/the-window-holds-still-after-the-reply",
         right1.get("state") == "A" and len(held) == 1 and held[0] == right1.get("window_after"),
         "after one bank right from bank 0 answered State A, the upper row reads the reply's window_after "
         "on every 20 ms poll for 1.5 s",
         {"state": right1.get("state"), "window_after": right1.get("window_after"),
          "rows_seen_in_order": held[:12], "distinct_changes": len(held) - 1},
         "send the bank press without its release in MCUChannel's press helper: Logic then holds "
         "both bank buttons and the row flips between two windows")
# A stable display can still name a different or ambiguous window. Check
# the independent witness before moving again, not just in the final report.
offsets = matching_offsets(right1["strips"], names, held[0])
if offsets != [8]:
    stop_walk("right-from-bank-0", "window_mismatch", started=True)
# A probe that moved forward and returned already exposed the next row.
# Two different redraws can both abbreviate the same eight AX names.
probed = [right1["step_windows"][1]] if right1["bank_steps_disambiguated"] else None
right2, held_right2 = checked_move("right-again", "right", held[0], expected=probed)
# A count-two replay can reproduce a wrong second window. Check the AX
# names independently before accepting that row as the return origin.
second_offsets = matching_offsets(right2["strips"], names, held_right2[0])
ev.note("862/right-again/matching-offsets", {"offsets": second_offsets})
if held_right2 == [initial] or second_offsets != [16]:
    stop_walk("right-again", "window_mismatch", started=True)
left1, held_left1 = checked_move("left-back", "left", held_right2[0], expected=held)
left0, held_left0 = checked_move("left-to-bank-0", "left", held_left1[0], expected=[initial])
count2, held_count2 = checked_move("right-count-2", "right", held_left0[0], expected=[held[0], held_right2[0]])

replies = {"left-at-bank-0": edge_left, "right-from-bank-0": right1, "right-again": right2,
           "left-back": left1, "left-to-bank-0": left0, "right-count-2": count2}


def summary(body):
    return {k: body.get(k) for k in ("state", "reason", "error", "window_before", "window_after",
                                     "strips", "bank_presses_sent", "upper_row_writes_observed",
                                     "bank_bookkeeping_before", "bank_bookkeeping_after")}


reading = {
    "walk_states": walk,
    "replies": {k: summary(v) for k, v in replies.items()},
    "a_replies_with_an_unchanged_window": sorted(
        k for k, v in replies.items()
        if v.get("state") == "A" and v.get("window_before") == v.get("window_after")),
    "a_replies_without_eight_strips": sorted(
        k for k, v in replies.items()
        if v.get("state") == "A" and len(v.get("strips") or []) != 8),
    "edge_left_state": edge_left.get("state"),
    "starting_edge_redrawn": unchanged_left_edge(first_left) and unchanged_left_edge(edge_left),
    "edge_left_reason": edge_left.get("reason"),
    "a_reply_count": sum(1 for v in replies.values() if v.get("state") == "A"),
}

ev.falsifiable(
    "862/state-a-only-when-the-redrawn-window-changed",
    lambda o: (o["a_reply_count"] >= 1
               and not o["a_replies_with_an_unchanged_window"]
               and not o["a_replies_without_eight_strips"]
               and o["edge_left_state"] == "B" and o["starting_edge_redrawn"]),
    reading,
    {**reading, "a_replies_with_an_unchanged_window": ["left-at-bank-0"],
     "edge_left_state": "A", "edge_left_reason": None},
    "at least one move was State A; every State A reply carries a window_after that differs from "
    "window_before and eight strip names; and the one press with no window to reach -- left at bank "
    "0 -- is State B with a fresh identical redraw. THE COUNTEREXAMPLE is the press-is-success shape: left at bank 0 reported as "
    "State A with its window unchanged, which is what a receipt built from the press would say",
    mutation="drop the `after.row != before.row` guard in MCUChannel.executeBank",
)

# Count 2 from bank 0 must land where two single presses from bank 0 landed. Measured 2026-09-27 on
# a48a5cb5: two presses sent back to back moved Logic one bank, and the reply still said State A.
def same_requested_walk(observation):
    first, second, double = observation["moves"]
    start, middle, end = first.get("window_before"), first.get("window_after"), second.get("window_after")
    if not all(isinstance(row, str) and len(row) == 56 and row.strip() for row in (start, middle, end)):
        return False
    if len({start, middle, end}) != 3 or observation["held"] != [[middle], [end], [end]]:
        return False
    # A single right press has at most one probe, immediately after its
    # requested redraw. If the replay probes the same bank, compare the
    # actual redraws too: different LCD rows can abbreviate the same names.
    probes = {}

    def matches(row, probe):
        return probes.get(row, probe) == probe and right_probe_matches(row, probe)

    for move, initial, steps in [(first, start, [middle]), (second, middle, [end]), (double, start, [middle, end])]:
        if (move.get("state") != "A" or move.get("direction") != "right"
                or move.get("window_before") != initial or move.get("window_after") != steps[-1]
                or not verified_redraw(move, steps, probe_matches=matches)):
            return False
        if len(steps) == 1 and len(move["step_windows"]) > 1:
            probes[steps[0]] = move["step_windows"][1]
    return probes.get(middle, end) == end


two_presses = {"moves": [right1, right2, count2], "held": [held, held_right2, held_count2]}
if not same_requested_walk(two_presses):
    stop_walk("right-count-2", "window_mismatch", started=True)
skipped = {**count2, "requested_step_windows": [right2.get("window_after")] * 2}
ev.falsifiable(
    "862/count-2-lands-where-two-single-presses-land",
    same_requested_walk,
    two_presses,
    {**two_presses, "moves": [right1, right2, skipped]},
    "count 2 starts on the same row and repeats both ordered redraws of two single right presses. "
    "THE COUNTEREXAMPLE repeats the final window in place of the first redraw",
    mutation="send all count presses back to back and poll once, as a48a5cb5 did",
)

# Retrace exactly the two witnessed windows. An unexpected row removes
# our basis for another request, even if it arrived with a verified reply.
return_moves, return_rows = [], []
previous = held_count2[0]
for index, target in enumerate((held[0], initial)):
    move, rows = checked_move(f"restore-left-{index}", "left", previous, expected=[target])
    return_moves.append(move)
    return_rows.append(rows)
    previous = rows[0]
body, final_rows = bank(d, "restore-left-2", {"direction": "left"})
back = [move["state"] for move in return_moves] + [body.get("state")]
if body.get("state") == "A":
    stop_walk("restore-left-2", "window_mismatch", started=True)
# An ignored press can also be State B. Require an actual identical redraw,
# and sample again after AX refresh in case selection has re-banked the surface.
sample_tracks("restored", initial)
after_refresh = row_changes_after(d)
# A selection change within the first bank can leave the LCD unchanged.
# Bracket the last watch with fresh AX reads just as at entry.
final_census = sample_tracks("after-restoration-watch", initial)
stable = stable_census(census, final_census)
restored = (previous == initial and unchanged_left_edge(body) and final_rows == after_refresh == [initial]
            and stable)
ev.restored("862/window-back-at-bank-0", restored,
            json.dumps({"states": back, "initial": initial, "final_rows": final_rows, "after_refresh": after_refresh}))

# The independent witness: Logic's own track list through Accessibility, not the LCD path.
ev.check("862/the-window-after-one-right-is-tracks-9-to-16",
         stable and offsets == [8] and held == [right1.get("window_after")],
         "all eight held LCD cells abbreviate tracks 9-16 and no other complete exposed window",
         {"stable_census": stable, "lcd": right1["strips"], "tracks_9_16": names[8:16], "matching_offsets": offsets},
         "return a different bank with abbreviated names that match more than one window")

# The optional exact comparison also requires unique six-character ASCII alphanumeric names.
# Compare the actual outward and return moves. This cannot prove follow-selection behavior.
if not stable:
    comparison = "unstable_census"
elif not restored:
    comparison = "restoration_unverified"
else:
    comparison = compare_windows(
        census, [right1, right2, left1, left0, count2, *return_moves], final_census,
        [held, held_right2, held_left1, held_left0, held_count2, *return_rows])
ev.note("862/exact-scribble-windows", {
    "fresh": final_census["fresh"], "fetched_at": final_census["fetched_at"],
    "comparison": comparison,
    "track_count": len(names),
})

d.close()
out = ev.write()
print(json.dumps(out, indent=1))
sys.exit(0 if E.is_clean(out) else 1)
