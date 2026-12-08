"""Live proof that `tracks.arm_only` on a row the project does not have writes nothing.

Usage:  LPM_EVIDENCE_ROOT=/abs/path/outside/repo \
        python3 live_1704_arm_only_missing_target_writes_nothing.py <worktree> <full-40-char-head-sha>

Needs a project with at least two tracks and none armed (the qualification fixture qualifies).

WHAT WAS WRONG
--------------
`arm_only` runs its disarm sweep before it arms the target and never checked the target against the
project. Measured 2026-12-08 on Logic 13.0 (7801), ko-KR, v3.20.3: with row 1 armed,
`arm_only {index: 99}` answered State C and row 1 then read back disarmed.

WHAT THIS CHECKS
----------------
Arm row 1, call `arm_only` on a row past the end, and read every row's arm flag back from
`logic://tracks`. The counterexample is the reading before the fix: the refusal, with row 1 disarmed.
The harness disarms row 1 again before it exits.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import evidence as E  # noqa: E402

if len(sys.argv) < 3 or len(sys.argv[2]) != 40:
    print(__doc__)
    sys.exit(1)

WT, HEAD = os.path.abspath(sys.argv[1]), sys.argv[2]
E.REPO = WT
E.BIN = f"{WT}/.build/release/LogicProMCP"
ev = E.Evidence(HEAD, os.environ["LPM_EVIDENCE_ROOT"], surface="non_ui")


TRACKS_URI = "logic://tracks"
# The refresh receipt names its sections by the resource they feed, so the section is derived
# from the URI rather than spelled here.
TRACKS_SECTION = TRACKS_URI.split("//", 1)[1]


def flags(d):
    """Refresh through the poller, then read every row's arm flag. The refresh receipt is kept so
    the run can show the poller actually re-read the tracks rather than serving a stale cache."""
    receipt = d.tool("logic_system", "refresh_cache") or {}
    rows = [row.get("isArmed") for row in d.resource(TRACKS_URI).get("data", [])]
    return rows, {"source": receipt.get("source"), "refreshed": receipt.get("refreshed"),
                  "changed_sections": receipt.get("changed_sections")}


d = E.Driver()
try:
    before_arm, receipt_start = flags(d)
    armed = d.tool("logic_tracks", "arm", {"index": 1, "enabled": True}) or {}
    before, receipt_staged = flags(d)
    missing = len(before) + 50
    refusal = d.tool("logic_tracks", "arm_only", {"index": missing}) or {}
    after, receipt_after = flags(d)
finally:
    try:
        d.tool("logic_tracks", "arm", {"index": 1, "enabled": False})
    finally:
        d.close()

reading = {"before_arm": before_arm, "arm_state": armed.get("state"), "before": before,
           "refusal_state": refusal.get("state"), "refusal_error": refusal.get("error"),
           "after": after, "receipts": {"start": receipt_start, "staged": receipt_staged,
                                         "after": receipt_after}}

ev.falsifiable(
    "1704/a-refused-arm-only-writes-nothing",
    lambda o: (o["refusal_state"] == "C" and len(o["before"]) > 1
               and o["before"][1] is True and o["after"] == o["before"]),
    reading,
    {"refusal_state": "C", "before": [False, True], "after": [False, False],
     "note": "the v3.20.3 reading: the request is refused and the armed row reads back disarmed"},
    "the request past the end of the project is refused and every row's arm flag reads back as it "
    "was before the call",
    mutation="delete the target-membership guard before the disarm sweep in TrackDispatcher arm_only",
)

ev.check("1704/every-read-came-from-a-fresh-poll",
         all(r["source"] == "ax_fallback_poller" for r in reading["receipts"].values())
         and reading["receipts"]["staged"]["refreshed"] is True
         and TRACKS_SECTION in (reading["receipts"]["staged"]["changed_sections"] or []),
         "every refresh ran the poller, and the refresh after the staging arm re-read the tracks "
         "section, so the readbacks are not a stale cache",
         str(reading["receipts"]), None)

ev.check("1704/the-staging-arm-ran",
         reading["arm_state"] == "A" and not any(before_arm or [True]),
         "the project started with no armed track and row 1 was armed before the call",
         f"before_arm={before_arm} arm_state={reading['arm_state']}", None)

ev.write()
print(__doc__)
