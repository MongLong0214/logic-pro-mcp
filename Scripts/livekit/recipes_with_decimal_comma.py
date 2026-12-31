#!/usr/bin/env python3
"""Rows of the command table while Logic writes numbers as in Germany (`+3,0 dB`).

The decimal mark follows the region of the system, not Logic's language (#1939), and every table run here has a region
with a point. This starts Logic with the region de_DE as an argument, which no preference keeps, runs the rows
and starts it again without.
"""
import argparse
from pathlib import Path
import subprocess
import sys
import time

HERE = Path(__file__).resolve().parent
LOGIC = "com.apple.logic10"


def running():
    return subprocess.run(["pgrep", "-x", "Logic Pro"], capture_output=True).returncode == 0


def restart(*arguments):
    """Logic runs without a document when the queue starts this; the start screen is closed by its own button."""
    subprocess.run(["osascript", "-e", f'tell application id "{LOGIC}" to quit saving no'], timeout=60)
    for _ in range(40):
        if not running():
            break
        time.sleep(1)
    else:
        raise SystemExit("Logic did not quit")
    subprocess.run(["open", "-b", LOGIC, *(["--args", *arguments] if arguments else [])], check=True)
    process = 'tell application "System Events" to tell process "Logic Pro" to '
    seen = False
    for _ in range(45):
        count = subprocess.run(["osascript", "-e", process + "count windows"], capture_output=True, text=True).stdout.strip()
        if count == "0" and seen:
            break
        if count not in ("", "0"):
            seen = True
            subprocess.run(["osascript", "-e", process + 'click (first button of window 1 whose subrole is "AXCloseButton")'],
                           capture_output=True)
        time.sleep(1)
    time.sleep(2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--only", required=True)
    args = parser.parse_args()
    try:
        restart("-AppleLocale", "de_DE")
        return subprocess.run([sys.executable, "-B", str(HERE / "recipe_runner.py"), "--only", args.only, "--limit", "600",
                               "--binary", args.binary, "--out", args.out]).returncode
    finally:
        restart()


if __name__ == "__main__":
    raise SystemExit(main())
