"""Rebuild the public measurement summary from its native AX evidence."""
from copy import deepcopy
from datetime import datetime
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from Scripts.observations.rename_limits import CASES, LABELS, ROOT, label, live_target, measure, MCP

KEY = "2026-12-14-issue-1692-track-name-limits"
RECORD = ROOT / "docs/observations" / (KEY + ".json")
RAW = RECORD.parent / "evidence" / RECORD.name


def check(condition, message):
    if not condition:
        raise ValueError(message)


def describe(key, text):
    return f"{key} ({len(text)} characters, {len(text.encode())} UTF-8 bytes)"


def summarize(runs):
    locales = LABELS["supported_locales"]
    check(set(runs) == set(locales), "missing or unexpected locale")
    times = set()
    results = []
    host = runs["ko-KR"]["host"]
    common = None
    for locale in locales:
        run = runs[locale]
        check(run["host"] == dict(host, locale=locale) and host["locale"] == "ko-KR"
              and all(host[k] for k in ("app", "version", "build", "os")), "invalid host")
        timestamp = datetime.fromisoformat(run["captured_at"])
        check(timestamp.tzinfo and timestamp.date().isoformat() == KEY[:10]
              and timestamp not in times, "invalid capture time")
        times.add(timestamp)
        proof = run["proof"]
        check(proof["title"] == f"Rename-{locale} - " + label("arrangeWindowTitleSuffix", locale)
              and proof["edit_menu"] == label("editMenuBar", locale), "wrong interface")
        check(type(run["index"]) is int and run["index"] >= 0, "invalid track index")
        check(run["original"] and run["restored"] == run["original"], "restoration failed")
        readings = run["readings"]
        check(set(readings) == set(CASES), "missing or unexpected input")
        accepted, truncated = [], []
        limit = max(len(row["observed"].encode()) for row in readings.values())
        for key, requested in CASES.items():
            row = readings[key]
            check(row["requested"] == requested, "input mismatch")
            observed = row["observed"]
            prefix = requested
            while len(prefix.encode()) > limit:
                prefix = prefix[:-1]
            check(observed and observed == prefix, "not the longest intact prefix")
            if observed == requested:
                accepted.append(describe(key, requested))
            else:
                truncated.append(describe(key, requested) + " → " + describe("readback", observed))
        check(any(len(s.encode()) == limit and readings[k]["observed"] == s for k, s in CASES.items())
              and any(len(s.encode()) == limit + 1 and readings[k]["observed"] != s for k, s in CASES.items()),
              "limit not bracketed")
        boundaries = dict(what="Native rename readback", accepted=accepted, truncated=truncated)
        if common is None:
            common = boundaries
        check(common == boundaries, "locale results disagree")
        results.append(dict(locale=locale, track_number=run["index"] + 1, verified_renames=len(accepted),
                            truncated_renames=len(truncated), original_restored=True))
    example = runs["ko-KR"]["readings"]["han171"]
    before, after = example["requested"], example["observed"]
    return dict(schema=3, id=KEY, date=KEY[:10], subject="Native track name length in ten interface languages",
                question="Which names survive a direct AX edit and live track readback?",
                verdict="works", issues=[1692], surface="arrange.track_headers", host=host,
                reverify=dict(kind="harness",
                              command="python3 Scripts/observations/rename_limits.py <binary> out.json <absolute-project-path> <locale>",
                              expected="For each locale, open a disposable QualFixtureR11 copy named Rename-<locale>.logicx. Select one track. Compare each observed prefix to the evidence and verify restoration.",
                              cost="One copy per language. Discard without saving."),
                depends=["Scripts/observations/rename_limits.py:measure"],
                evidence=["evidence/" + RAW.name],
                method="The host block identifies the Korean run. Each capture includes its own host, time, window title and Edit menu. The probe set AXValue on the selected track's native rename editor, then refreshed the live track list after the editor closed. The server provided reads only.",
                observations=[common] + results,
                conclusion=(f"All tested languages preserved up to {limit} UTF-8 bytes. Longer names "
                            "returned the longest whole-character prefix within that byte budget. "
                            f"For example, {len(before)} Han characters take {len(before.encode())} bytes "
                            f"and read back as {len(after)} characters occupying {len(after.encode())} bytes."),
                limits=["One host and project layout. The readback precedes saving or reopening.",
                        "The direct edit bypassed server validation. This does not change the public API."],
                supersedes=None, canon_not_applicable=dict(reason="Measures name storage without introducing interface vocabulary."))


def verify(summary, runs):
    check(summary == summarize(runs), "summary differs from native rename evidence")


class RenameLimits(unittest.TestCase):
    def setUp(self):
        self.runs = json.loads(RAW.read_text())
        self.summary = json.loads(RECORD.read_text())

    def test_record(self):
        verify(self.summary, self.runs)

    def test_summary_edits_fail(self):
        for i, field in [(1, "verified_renames"), (1, "track_number"), (0, "accepted"), (0, "truncated")]:
            changed = deepcopy(self.summary)
            changed["observations"][i][field] = "changed"
            with self.assertRaisesRegex(ValueError, "summary differs"):
                verify(changed, self.runs)

    def test_wrong_language_or_host_fails(self):
        for key in ("host", "proof", "captured_at"):
            changed = deepcopy(self.runs)
            changed["en-US"][key] = changed["ko-KR"][key]
            with self.assertRaises(ValueError):
                verify(self.summary, changed)

    def test_truncated_prefix_must_match_exactly(self):
        row = self.runs["en-US"]["readings"]["latin512"]
        row["observed"] = row["observed"][:-1]
        with self.assertRaisesRegex(ValueError, "prefix"):
            verify(self.summary, self.runs)

    def test_absent_restore_fails(self):
        self.runs["en-US"]["restored"] = None
        with self.assertRaisesRegex(ValueError, "restoration"):
            verify(self.summary, self.runs)

    def test_bad_readback_fails(self):
        self.runs["en-US"]["readings"]["han255"]["observed"] = "wrong"
        with self.assertRaises(ValueError):
            verify(self.summary, self.runs)

    @patch("Scripts.observation_host.host", return_value={})
    @patch("Scripts.observations.rename_limits.CASES", {"probe": "new"})
    @patch("time.sleep")
    def test_failed_restoration_fails_run(self, sleep, host):
        editor = Mock(locale="en-US", proof={})
        client = Mock()
        names = iter(["old", "old"] + ["new"] * 6)
        client.tracks.side_effect = lambda: {
            "source": "ax_live", "readable": True,
            "data": [{"isSelected": True, "name": next(names)}]}
        with self.assertRaisesRegex(RuntimeError, "not restored"):
            measure(client, editor)
        editor.write.assert_called_with("new", "old")

    def test_missing_locale_fails(self):
        self.runs.pop("ja-JP")
        with self.assertRaisesRegex(ValueError, "missing"):
            verify(self.summary, self.runs)

    def test_malformed_read_reports_parse_error(self):
        client = MCP.__new__(MCP)
        client.rpc = lambda *args: {"result": {"contents": [{"text": "{"}]}}
        with self.assertRaises(json.JSONDecodeError):
            client.tracks()

    @patch("time.sleep")
    def test_selection_must_be_unique_and_live(self, delay):
        client = MCP.__new__(MCP)
        for source, states in [("cache", [True]), ("ax_live", [True, True]), ("ax_live", [True, None])]:
            client.tracks = lambda: {"source": source, "readable": True,
                                     "data": [{"name": "A", "isSelected": s} for s in states]}
            self.assertIsNone(live_target(client))


if __name__ == "__main__":
    unittest.main()
