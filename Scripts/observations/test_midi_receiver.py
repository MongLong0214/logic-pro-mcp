"""Replay server receipts and receiver packets without starting Logic."""
from copy import deepcopy
from datetime import datetime
import hashlib
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, call, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from Scripts.observations import midi_receiver as probe

KEY = "2026-12-14-issue-1692-midi-receiver.json"
DOCS = ROOT / "docs/observations"
CATALOG = json.loads((ROOT / "docs/locale/ui-labels.json").read_text())
# The retained run is judged by the Logic its record names. A later version step does not make it another run.
CATALOG["logic"] = {key: json.loads((DOCS / KEY).read_text())["host"][key] for key in ("app", "version", "build")}
CLOCK = {"numer": 1, "denom": 1}


def packet(data, ms):
    return dict(bytes=data, timeStamp=ms * 1_000_000, received=ms * 1_000_000)


def summary(run):
    probe.check_host(CATALOG, run["host"])
    if (datetime.fromisoformat(run["captured_at"]).utcoffset() is None or run["channel"] != 1
            or run["logic_recording"] != "unmeasured" or run["audible"] != "unmeasured"
            or len(run["rows"]) != len(list(probe.cases()))):
        raise ValueError("incorrect scope")
    clock = run["timebase"]
    holds = []
    for (command, params, expected), row in zip(probe.cases(), run["rows"]):
        if (row["command"], row["params"]) != (command, params):
            raise ValueError("different request")
        probe.verify(command, params, expected, row["receipt"], row["packets"], clock)
        if params.get("duration_ms"):
            holds.append({"what": f'{params["duration_ms"]} ms note',
                          "result": f'{probe.elapsed(row["packets"], clock):.3f} ms between on and off'})
    probe.verify_cancelled(run["cancelled"], clock)
    released = probe.elapsed(run["cancelled"]["before_cancel"] + run["cancelled"]["after_cancel"], clock)
    return [
        {"what": "Chord and single note", "result": "1 and 128 notes per chord, zero-duration note, exact on/off order"},
        *holds,
        {"what": "MIDI pitch-bend message 0xE0", "result": "6 endpoint and center sends matched, 3 invalid requests refused with no packets"},
        {"what": "Cancelled chord", "result": f"3 note-ons and 3 matching note-offs within {released:.3f} ms"},
    ]


class ReceiverTests(unittest.TestCase):
    def test_evidence(self):
        record = json.loads((DOCS / KEY).read_text())
        raw = (DOCS / "evidence" / KEY).read_bytes()
        self.assertEqual(record["evidence_sha256"], hashlib.sha256(raw).hexdigest())
        self.assertEqual(record["evidence"], ["evidence/" + KEY])
        run = json.loads(raw)
        prior = run["prior_attempt"]
        self.assertLess(datetime.fromisoformat(prior["ended_at"]), datetime.fromisoformat(run["captured_at"]))
        self.assertEqual(prior["duration_ms"], 2000)
        self.assertGreater(float(prior["diagnostic"].split()[-2]), 2000 + probe.TOLERANCE_MS)
        self.assertEqual(record["verdict"], "partial")
        self.assertEqual(record["observations"], [
            {"what": "Earlier 2000 ms trial", "result": prior["diagnostic"]}, *summary(run)])
        self.assertEqual(record["date"], run["captured_at"][:10])
        for k, v in record["host"].items():
            self.assertEqual(run["host"][k], v)

    def test_scope_and_time(self):
        run = json.loads((DOCS / "evidence" / KEY).read_text())
        for field in ("title", "menu", "locale", "build", "version"):
            changed = deepcopy(run)
            changed["host"][field] = "unknown"
            with self.subTest(field=field), self.assertRaises(ValueError):
                summary(changed)
        for changed in (dict(run, audible=True), dict(run, logic_recording=True),
                        dict(run, rows=run["rows"][:-1]), dict(run, captured_at="2020-01-01T10:00:00")):
            with self.assertRaises(ValueError):
                summary(changed)

    def test_boundaries(self):
        vectors = list(probe.cases())
        self.assertEqual([len(v[2]) for v in vectors], [2, 256, 2, 2, 2] + [1] * 6 + [0] * 3)
        self.assertEqual(vectors[1][2][127:129], [[144, 127, 1], [128, 0, 0]])
        self.assertEqual([v[1]["duration_ms"] for v in vectors[2:5]], [0, 500, 2000])
        self.assertEqual([v[1]["signed_value"] for v in vectors[5:8]], [-8192, 8191, 0])
        self.assertEqual([v[1]["value"] for v in vectors[8:11]], [0, 16383, 8192])
        self.assertEqual([v[1] for v in vectors[-3:]], [
            {"value": 16384}, {"signed_value": -8193}, {"value": 8192, "signed_value": 0}])

    def test_packets_and_timebase(self):
        command, params, expected = list(probe.cases())[3]
        receipt = dict(operation="midi.send_note", success=True, verified=False, state="B", message_count=2)
        packets = [packet(expected[0], 10), packet(expected[1], 510)]
        probe.verify(command, params, expected, receipt, packets, CLOCK)
        self.assertEqual(probe.elapsed(packets, dict(numer=2, denom=1)), 1000)
        for bad in ([], packets[:1], packets[::-1], packets * 2, [packet(sum(expected, []), 10)],
                    [packets[0], packet(expected[1], 611)], [packets[0], packet(expected[1], 409)]):
            with self.assertRaises(ValueError):
                probe.verify(command, params, expected, receipt, bad, CLOCK)
        for change in (dict(success=False), dict(verified=True), dict(operation="midi.send_chord"),
                       dict(state="C"), dict(message_count=1)):
            with self.assertRaises(ValueError):
                probe.verify(command, params, expected, dict(receipt, **change), packets, CLOCK)
        packets[0]["timeStamp"] = 0
        self.assertEqual(probe.elapsed(packets, CLOCK), 500)

    def test_refusals_require_silence_and_invalid_params(self):
        case = list(probe.cases())[-1]
        receipt = dict(success=False, state="C", error="invalid_params")
        probe.verify(*case, receipt, [], CLOCK)
        with self.assertRaises(ValueError):
            probe.verify(*case, receipt, [packet([224, 0, 64], 1)], CLOCK)
        with self.assertRaises(ValueError):
            probe.verify(*case, dict(receipt, error="unavailable"), [], CLOCK)

    def test_cancel_releases_each_started_note_before_normal_expiry(self):
        before = [packet(sum(probe.ONS, []), 1)]
        after = [packet(sum(probe.OFFS, []), 50)]
        with patch.object(probe, "drain", side_effect=[before, after, []]), patch.object(probe.time, "sleep"):
            server = Mock()
            row = probe.cancel_chord(server, Mock(), CLOCK)
            request, cancel = [c.args[0] for c in server._write.call_args_list]
            self.assertEqual(cancel["method"], "notifications/cancelled")
            self.assertEqual(cancel["params"]["requestId"], request["id"])
        for off in ([], [packet(sum(probe.OFFS[:-1], []), 50)], [packet(sum(probe.OFFS, []), 10001)]):
            with self.assertRaises(ValueError):
                probe.verify_cancelled(dict(row, after_cancel=off), CLOCK)

    def test_replay_requests_and_cleanup(self):
        run = json.loads((DOCS / "evidence" / KEY).read_text())
        with patch.object(probe, "Server") as server_cls, patch.object(probe.subprocess, "Popen") as popen, \
                patch.object(probe.time, "sleep"), patch.object(probe, "read_line") as read_line:
            server = server_cls.return_value
            server.stop.return_value = {"pid_gone": True}
            server.tool.side_effect = [{}] + [{"body": row["receipt"]} for row in run["rows"]]
            sink = popen.return_value.__enter__.return_value
            sink.returncode = 0
            payloads = [run["timebase"]] + [row["packets"] for row in run["rows"]]
            payloads += [run["cancelled"]["before_cancel"], run["cancelled"]["after_cancel"], []]
            read_line.side_effect = [json.dumps(payload) for payload in payloads]
            guard = Mock(return_value=run["host"])
            replay = probe.measure("server", "receiver", guard)
            self.assertEqual(summary(replay), summary(run))
            self.assertEqual(server.tool.call_args_list, [
                call("logic_midi", "list_ports", timeout_s=15),
                *[call("logic_midi", row["command"], dict(channel=1, **row["params"]), timeout_s=10)
                  for row in run["rows"]]])
            self.assertEqual(guard.call_count, len(run["rows"]) + 3)
            sink.stdin.close.assert_called_once()
            server.stop.assert_called_once()

    def test_no_send_without_receiver(self):
        with patch.object(probe, "Server") as server_cls, patch.object(probe.subprocess, "Popen") as popen, \
                patch.object(probe, "read_line", side_effect=TimeoutError):
            server = server_cls.return_value
            server.stop.return_value = {"pid_gone": True}
            with self.assertRaises(TimeoutError):
                probe.measure("server", "receiver", lambda: {"pid": 1})
            server.tool.assert_called_once_with("logic_midi", "list_ports", timeout_s=15)
            popen.return_value.__enter__.return_value.stdin.close.assert_called_once()
            server.stop.assert_called_once()

    def test_shutdown_keeps_original_failure(self):
        for failure in (None, OSError("failed stop")):
            with patch.object(probe, "Server") as server_cls:
                server = server_cls.return_value
                server.start.side_effect = TimeoutError("original")
                server.stop.return_value = {"pid_gone": False}
                server.stop.side_effect = failure
                with self.assertRaises((RuntimeError, OSError)) as caught:
                    probe.measure("server", "receiver", lambda: {"pid": 1})
                self.assertIsInstance(caught.exception.__cause__, TimeoutError)

    def test_changed_target_refuses_before_send(self):
        server = Mock()
        with self.assertRaises(RuntimeError):
            probe.collect(server, None, Mock(return_value={"pid": 2}), {"pid": 1}, CLOCK)
        server.tool.assert_not_called()


if __name__ == "__main__":
    unittest.main()
