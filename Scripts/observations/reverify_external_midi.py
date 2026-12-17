"""Replay a pair of direct AX child reads from a newly created external MIDI strip."""

import json
from pathlib import Path
import sys


def verify(data):
    if data["track_delta"] != 1 or data["observed_track_type"] != "unknown":
        raise ValueError("expected one new track with unresolved type")
    first, second = data["samples"]
    if first != second:
        raise ValueError("strip changed between reads")
    if first["help"] != {"status": -25212, "value": None}:
        raise ValueError("strip did not report AXError.noValue")
    children = first["children"]
    roles = ["AXTextField", "AXButton", "AXSlider", "AXTextField", "AXSlider",
             "AXGroup", "AXPopUpButton"] + ["AXButton", "AXSlider"] * 2
    if [row["role"] for row in children] != roles or not first["path"].endswith("/AXLayoutItem[0]"):
        raise ValueError("unexpected inspector shape")
    for i, row in enumerate(children):
        expected = f"{first['path']}/{row['role']}[{i}]"
        if row["path"] != expected or row["status"] != -25212 or row["help"] is not None:
            raise ValueError(f"child {i} missing or help status changed")
    controls = children[-4:]
    if not data["assignment_description"] or any(
        row["description"] != data["assignment_description"] for row in controls
    ):
        raise ValueError("unexpected assignment control description")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("supply one inspector evidence file")
    verify(json.loads(Path(sys.argv[1]).read_text(encoding="utf-8")))
    print("Both inspector readings agree on the controls and missing help.")
