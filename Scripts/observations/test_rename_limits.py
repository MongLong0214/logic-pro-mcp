"""Offline checks for the disposable track-name boundary probe."""
import runpy
import unittest
from unittest.mock import patch
from pathlib import Path

probe = runpy.run_path(str(Path(__file__).with_name("rename-length-and-goto-past-end.py")))["probe_names"]


class Client:
    def __init__(self):
        self.name = "Original"
        self.writes = []
        self.selected = True
        self.source = "ax_live"

    def read(self, uri):
        return {"readable": True, "source": self.source, "data": [{"name": self.name, "isSelected": self.selected}]}

    def call(self, tool, command, params=None):
        if command == "refresh_cache":
            return {}
        if command != "rename":
            raise AssertionError(command)
        name = params["name"]
        self.writes.append(name)
        if len(name) > 255 or len(name.encode()) > 510:
            return {"state": "C", "error": "invalid_params", "write_attempted": False}
        self.name = name
        return {"state": "A", "verified": True, "observed": name}


class RenameLimits(unittest.TestCase):
    def setUp(self):
        delay = patch("time.sleep")
        delay.start()
        self.addCleanup(delay.stop)

    def test_wrong_state_cannot_pass_as_refusal(self):
        client = Client()
        call = client.call

        def wrong_state(*args):
            body = call(*args)
            if body.get("error"):
                body["state"] = "B"
            return body

        client.call = wrong_state
        result = probe(client, lambda: None)
        self.assertFalse(result["passed"])
        self.assertTrue(result["restored"])

    def test_unverified_selection_prevents_rename(self):
        client = Client()
        client.selected = False
        with self.assertRaisesRegex(RuntimeError, "select"):
            probe(client, lambda: None)
        self.assertEqual(client.writes, [])

    def test_uses_live_selected_index(self):
        client = Client()
        read, call = client.read, client.call

        def rows(uri):
            result = read(uri)
            result["data"].insert(0, {"name": "Other", "isSelected": False})
            return result

        def checked(tool, command, params=None):
            if command == "rename":
                self.assertEqual(params["index"], 1)
            return call(tool, command, params)

        client.read, client.call = rows, checked
        self.assertTrue(probe(client, lambda: None)["passed"])

    def test_ambiguous_selection_prevents_rename(self):
        client = Client()
        for value in (True, None, 0):
            rows = [{"name": "First", "isSelected": True}, {"name": "Second", "isSelected": value}]
            client.read = lambda uri: {"source": "ax_live", "readable": True, "data": rows}
            with self.assertRaises(RuntimeError):
                probe(client, lambda: None)
        self.assertEqual(client.writes, [])

    def test_lost_selection_blocks_restoration(self):
        client = Client()
        call = client.call

        def lose_selection(tool, command, params=None):
            if command == "rename":
                client.selected = False
            return call(tool, command, params)

        client.call = lose_selection
        with self.assertRaisesRegex(RuntimeError, "restoration"):
            probe(client, lambda: None)
        self.assertEqual(len(client.writes), 1)

    def test_failed_restoration_fails_the_run(self):
        client = Client()
        call = client.call

        def refuse_restore(tool, command, params=None):
            if command == "rename" and params["name"] == "Original":
                return {"verified": False}
            return call(tool, command, params)

        client.call = refuse_restore
        result = probe(client, lambda: None)
        self.assertFalse(result["passed"])
        self.assertFalse(result["restored"])

    def test_boundaries_and_restoration(self):
        client = Client()
        result = probe(client, lambda: None)
        self.assertTrue(result["passed"])
        self.assertEqual(client.name, "Original")
        self.assertEqual([(r["characters"], r["bytes"]) for r in result["rename"]],
                         [(255, 255), (256, 256), (170, 510), (171, 511),
                          (170, 510), (171, 513), (238, 510)])

    def test_placeholder_never_becomes_restore_target(self):
        client = Client()
        client.source = "cache"
        with self.assertRaises(RuntimeError):
            probe(client, lambda: None)
        self.assertEqual(client.writes, [])

    def test_document_change_prevents_restore_into_another_project(self):
        client = Client()
        def check():
            if client.writes:
                raise RuntimeError("project changed")
        with self.assertRaises(RuntimeError):
            probe(client, check)
        self.assertEqual(len(client.writes), 1)

    def test_receipt_alone_does_not_prove_storage(self):
        client = Client()
        client.read = lambda uri: {"source": "ax_live", "readable": True, "data": [{"name": "Original", "isSelected": True}]}
        result = probe(client, lambda: None)
        self.assertFalse(result["passed"])
        self.assertTrue(result["restored"])
        self.assertEqual(len(result["rename"]), 1)


if __name__ == "__main__":
    unittest.main()
