#!/usr/bin/env python3
"""Prove the #993 harness's `osa` never ends System Events, which every session on this Mac shares.

A System Events respawned in the middle of a run can refuse GUI scripting with -25211. `osa` records
that and returns None. The cases fake `subprocess.run`, so nothing here runs osascript.

    python3 test_osa_leaves_system_events_alone.py
"""
import importlib.util
import os
import subprocess
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
NAME = "live_993_plugin_root_menu_in_every_locale.py"
REFUSED = "osascript에 보조 접근이 허용되지 않습니다. (-25211)"
NO_OBJECT = "execution error: System Events got an error: Can't get window 1. (-1728)"

failed = 0


def check(label, ok):
    global failed
    print(("ok   " if ok else "FAIL ") + label)
    failed += 0 if ok else 1


def load():
    saved = sys.argv
    sys.argv = ["x"]
    try:
        spec = importlib.util.spec_from_file_location(NAME[:-3], os.path.join(HERE, NAME))
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
    finally:
        sys.argv = saved
    return module


def drive(module, answer):
    """Run `osa` against one canned osascript result; return (result, programs run)."""
    calls = []

    def run(argv, **_):
        calls.append(os.path.basename(argv[0]))
        if isinstance(answer, BaseException):
            raise answer
        return subprocess.CompletedProcess(argv, *answer)

    module.subprocess = types.SimpleNamespace(run=run, TimeoutExpired=subprocess.TimeoutExpired)
    del module.SYSTEM_EVENTS_REFUSALS[:]
    return module.osa('tell application "System Events" to get name of every window'), calls


module = load()
for label, answer, want, refusals in (
    ("a refusal (-25211)", (1, "", REFUSED), None, 1),
    ("another error (-1728)", (1, "", NO_OBJECT), None, 0),
    ("an answer", (0, "1\n", ""), "1", 0),
    ("a timeout", subprocess.TimeoutExpired("osascript", 20), None, 0),
):
    result, calls = drive(module, answer)
    check(f"{label}: returns {want!r} after one osascript and nothing else",
          result == want and calls == ["osascript"])
    check(f"{label}: {refusals} refusal(s) recorded", len(module.SYSTEM_EVENTS_REFUSALS) == refusals)

sys.exit(1 if failed else 0)
