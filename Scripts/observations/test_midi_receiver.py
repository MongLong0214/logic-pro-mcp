"""Replay receiver packets and send receipts independently of the live host."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, call, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from Scripts.observations import midi_receiver as probe
from Scripts.observations.midi_receiver import cases, check_host, collect, verify

KEY = "2026-12-14-issue-1692-midi-receiver.json"
DOCS = ROOT / "docs/observations"
CATALOG = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())


def summary(run):
    check_host(CATALOG, run["host"])
    if (run["channel"] != 1 or run["logic_recording"] != "unmeasured"
            or run["audible"] != "unmeasured" or len(run["rows"]) != len(list(cases()))):
        raise ValueError("incorrect scope")
    packets = messages = 0
    for (command, params, expected), row in zip(cases(), run["rows"]):
        if (row["command"], row["params"]) != (command, params):
            raise ValueError("different request")
        count = verify(command, expected, row["sent"], row["packets"])
        if row["message_count"] != count:
            raise ValueError("different count")
        packets += len(row["packets"])
        messages += count
    return {"what": run["host"]["locale"],
            "result": f'{len(run["rows"])} sends, {packets} receiver packets, {messages} messages in order'}


class ReceiverTests(unittest.TestCase):
    def test_all_locales(self):
        record = json.loads((DOCS / KEY).read_text())
        raw = (DOCS / "evidence" / KEY).read_bytes()
        self.assertEqual(record["evidence_sha256"], hashlib.sha256(raw).hexdigest())
        runs = json.loads(raw)
        self.assertEqual(record["evidence"], ["evidence/" + KEY])
        self.assertEqual([r["host"]["locale"] for r in runs], CATALOG["supported_locales"])
        self.assertEqual(record["observations"], [summary(run) for run in runs])
        for run in runs:
            for key in ("app", "version", "build", "os"):
                self.assertEqual(run["host"][key], record["host"][key])
        for k, v in record["host"].items():
            self.assertEqual(runs[0]["host"][k], v)

    def test_locale_proof_is_bound_to_the_capture(self):
        english, korean = json.loads((DOCS / "evidence" / KEY).read_text())[:2]
        for field in ("title", "menu", "locale", "build", "version"):
            changed = deepcopy(english)
            changed["host"][field] = korean["host"][field] if field in ("title", "menu", "locale") else "unknown"
            with self.subTest(field=field), self.assertRaises(ValueError):
                summary(changed)

    def test_incomplete_or_overclaimed_results_fail(self):
        run = json.loads((DOCS / "evidence" / KEY).read_text())[0]
        for changed in (dict(run, audible=True), dict(run, logic_recording=True),
                        dict(run, rows=run["rows"][:-1]), dict(run, channel=2)):
            with self.assertRaises(ValueError):
                summary(changed)
        for field, value in (("params", {"value": 0}), ("message_count", 0), ("packets", [])):
            changed = deepcopy(run)
            changed["rows"][-1][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                summary(changed)

    def test_boundary_vectors(self):
        vectors = list(cases())
        self.assertEqual([len(v[2]) for v in vectors], [2, 256, 2, 1, 1, 1, 1, 1, 1])
        self.assertEqual(vectors[1][2][127:129], [[144, 127, 1], [128, 0, 0]])
        self.assertEqual([v[1]["signed_value"] for v in vectors[3:6]], [-8192, 8191, 0])
        self.assertEqual([v[1]["value"] for v in vectors[6:]], [0, 16383, 8192])

    def test_packets(self):
        command, _, expected = list(cases())[2]
        receipt = dict(operation="midi.send_note", success=True, verified=False, state="B", message_count=2)
        self.assertEqual(verify(command, expected, receipt, [sum(expected, [])]), 2)
        for packets in ([], expected[:1], expected[::-1], expected * 2, [[144], [60, 64]], [[144, 60, 1], expected[1]]):
            with self.assertRaises(ValueError):
                verify(command, expected, receipt, packets)
        for change in (dict(success=False), dict(verified=True), dict(operation="midi.send_chord"),
                       dict(state="C"), dict(message_count=1)):
            with self.assertRaises(ValueError):
                verify(command, expected, dict(receipt, **change), expected)

    def test_replay_live_requests_and_cleanup(self):
        run = json.loads((DOCS / "evidence" / KEY).read_text())[0]
        with patch.object(probe, "Server") as server_cls, patch.object(probe.subprocess, "Popen") as popen, \
                patch.object(probe.time, "sleep"), patch.object(probe, "read_line") as read_line:
            server = server_cls.return_value
            server.stop.return_value = {"pid_gone": True}
            server.tool.side_effect = [{}] + [{"body": row["sent"]} for row in run["rows"]]
            sink = popen.return_value.__enter__.return_value
            sink.returncode = 0
            read_line.side_effect = ["ready"] + [json.dumps(row["packets"]) for row in run["rows"]]
            guard = Mock(return_value=run["host"])
            self.assertEqual(probe.measure("server", "receiver", guard), run)
            self.assertEqual(server.tool.call_args_list, [
                call("logic_midi", "list_ports", timeout_s=15),
                *[call("logic_midi", row["command"], dict(channel=1, **row["params"]), timeout_s=10)
                  for row in run["rows"]]])
            self.assertEqual(guard.call_count, len(run["rows"]) + 2)
            sink.stdin.close.assert_called_once()
            server.stop.assert_called_once()

    def test_no_send_without_ready_receiver(self):
        with patch.object(probe, "Server") as server_cls, patch.object(probe.subprocess, "Popen") as popen, \
                patch.object(probe, "read_line", side_effect=TimeoutError):
            server = server_cls.return_value
            server.stop.return_value = {"pid_gone": True}
            with self.assertRaises(TimeoutError):
                probe.measure("server", "receiver", lambda: {"pid": 1})
            server.tool.assert_called_once_with("logic_midi", "list_ports", timeout_s=15)
            popen.return_value.__enter__.return_value.stdin.close.assert_called_once()
            server.stop.assert_called_once()

    def test_changed_target_refuses_before_send(self):
        server = Mock()
        with self.assertRaises(RuntimeError):
            collect(server, None, Mock(return_value={"pid": 2}), {"pid": 1})
        server.tool.assert_not_called()


if __name__ == "__main__":
    unittest.main()
