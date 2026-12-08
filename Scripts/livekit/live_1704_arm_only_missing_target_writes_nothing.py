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


def flags(d):
    d.tool("logic_system", "refresh_cache")
    return [row.get("isArmed") for row in d.resource("logic://tracks").get("data", [])]


d = E.Driver()
try:
    before_arm = flags(d)
    armed = d.tool("logic_tracks", "arm", {"index": 1, "enabled": True}) or {}
    before = flags(d)
    missing = len(before) + 50
    refusal = d.tool("logic_tracks", "arm_only", {"index": missing}) or {}
    after = flags(d)
finally:
    try:
        d.tool("logic_tracks", "arm", {"index": 1, "enabled": False})
    finally:
        d.close()

reading = {"before_arm": before_arm, "arm_state": armed.get("state"), "before": before,
           "refusal_state": refusal.get("state"), "refusal_error": refusal.get("error"),
           "after": after}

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

ev.check("1704/the-staging-arm-ran",
         reading["arm_state"] == "A" and not any(before_arm or [True]),
         "the project started with no armed track and row 1 was armed before the call",
         f"before_arm={before_arm} arm_state={reading['arm_state']}", None)

ev.write()
print(__doc__)
