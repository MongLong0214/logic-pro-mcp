#!/usr/bin/env python3
"""No live script ends Logic or closes a project that it does not name as its own (1 January 2027: a song was closed without saving)."""
import re
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import logic_documents as D  # noqa: E402


def outcome(opened, own):
    """Runs the real script with the lines that speak to Logic replaced, so no Logic is needed."""
    listed = "{" + ", ".join(f'"{p}"' for p in opened) + "}"
    script = (D.OWN_ONLY.replace(D.RUNNING, "").replace(f'tell application id "{D.LOGIC}"', "if true then").replace("end tell", "end if")
              .replace("(get path of every document)", listed).replace("WHAT", 'return "done"'))
    return subprocess.run(["/usr/bin/osascript", "-e", script, *own], capture_output=True, text=True, timeout=20)


@unittest.skipUnless(Path("/usr/bin/osascript").exists(), "AppleScript runs on macOS only")
class OwnProjectsOnly(unittest.TestCase):
    song = "/Users/a/Music/Song.logicx"
    copy = "/private/tmp/run/Probe.logicx"

    def test_nothing_open_or_only_our_copy(self):
        for opened in ([], [self.copy], [self.copy + "/"]):
            self.assertEqual(outcome(opened, [self.copy]).stdout.strip(), "done", opened)

    def test_any_other_project_stops_it(self):
        for opened, own in (([self.song], []), ([self.song], [self.copy]), ([self.copy, self.song], [self.copy]),
                            (["/private/tmp/RUN/Probe.logicx"], [self.copy])):
            answer = outcome(opened, own)
            self.assertNotEqual(answer.returncode, 0, opened)
            self.assertIn("is open", answer.stderr)


class EveryScript(unittest.TestCase):
    def test_a_refusal_and_a_silent_logic_raise(self):
        for effect in ([subprocess.CompletedProcess([], 1, "", "a project that is not this run's own is open: x")],
                       subprocess.TimeoutExpired("osascript", 1)):
            with mock.patch.object(D.subprocess, "run", side_effect=effect), self.assertRaises(D.SomebodysProject):
                D.quit_logic()

    def test_no_script_ends_logic_or_closes_everything_by_itself(self):
        blunt = re.compile(r"(quit saving no|close every document saving no)")
        allowed = {"logic_documents.py", "locale-switch.sh"}  # locale-switch.sh looks for its own fixture before it quits
        found = []
        for folder in (HERE, HERE.parent / "observations", HERE.parent):
            for file in sorted([*folder.glob("*.py"), *folder.glob("*.sh")]):
                if file.name not in allowed and not file.name.startswith("test_") and blunt.search(file.read_text(errors="replace")):
                    found.append(file.name)
        self.assertEqual(found, [])


if __name__ == "__main__":
    unittest.main()
