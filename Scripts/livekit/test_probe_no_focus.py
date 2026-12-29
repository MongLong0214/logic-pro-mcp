import unittest
from types import SimpleNamespace
from unittest.mock import patch

import probe_no_focus as probe


class NoFocusProbeTests(unittest.TestCase):
    def setUp(self):
        self.info = dict(visible=["Parent", "Member", "Audio"], stacks=["Parent"],
                         source="Audio", peer="Member",
                         rows=[dict(name=name, depth=depth) for name, depth in
                               [("Parent", 0), ("Member", 1), ("Audio", 0)]])
        self.names = self.info["visible"].copy()
        self.transport = {"play": 0, "record": 0}
        self.armed = [0, 0, 0]
        self.ax = SimpleNamespace(children=lambda row: ["triangle"] if row == 0 else [],
                                  f={"AXUIElementCopyAttributeValue": lambda *_: (-25212, None)})
        self.damage = None

    def get(self, item, key):
        if item == "triangle":
            return "AXDisclosureTriangle" if key == "AXRole" else 1
        return self.transport[item]

    def call(self, method, params):
        if method == "tracks.rename":
            self.assertEqual(params["index"], 0)
            self.names[0] = params["name"]
            if self.damage == "member":
                self.names[1] = "Changed"
        else:
            self.armed[params["index"]] = params["enabled"]
            if self.damage:
                self.transport[self.damage] = 1
        return {"state": "A"}, False

    def run_point(self, point):
        def read(_, op):
            return self.names.copy(), (self.armed if op == "arm" else self.names).copy()

        with patch.object(probe, "owned", return_value="window"), patch.object(probe, "no_focus"), \
                patch.object(probe, "read", read), patch.object(probe.time, "monotonic", side_effect=[0, 5]):
            probe.measure(self, self.info, point)

    def headers(self):
        return [0, 1, 2]

    def app(self):
        return "app"

    def pane(self, name):
        return name

    def note(self, **kwargs):
        pass

    def read_tracks(self):
        return self.names.copy()

    def test_expanded_parent_is_exercised(self):
        self.assertIn("stack-rename", probe.COMMANDS)
        self.run_point("stack-rename")
        self.assertEqual(self.names, ["No Focus Probe", "Member", "Audio"])

    def test_member_rename_fails(self):
        self.damage = "member"
        with self.assertRaisesRegex(RuntimeError, "Changed"):
            self.run_point("stack-rename")

    def test_arm_must_leave_transport_stopped(self):
        for key in ("play", "record"):
            with self.subTest(key=key):
                self.damage = key
                self.transport = {"play": 0, "record": 0}
                self.armed = [0, 0, 0]
                with self.assertRaisesRegex(RuntimeError, "transport active"):
                    self.run_point("arm")
