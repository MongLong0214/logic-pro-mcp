"""Offline checks for the background probe. No Logic process is required."""
from unittest import TestCase
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

import logic_live_ax as L
import probe_1906 as probe


class BackgroundTests(TestCase):
    def setUp(self):
        self.it = probe.Background.__new__(probe.Background)
        self.it.L = L
        self.it.point = "transport.play"
        self.it.note = Mock()
        self.it.window = lambda: "window"
        self.tree = {"window": ["toolbar"], "toolbar": ["views", "transport", "position"],
                     "views": ["other"], "transport": ["play"], "position": ["bar"]}
        self.fields = {
            "toolbar": dict(AXRole="AXToolbar"),
            "views": dict(AXRole="AXGroup", AXDescription="Control Bar"),
            "other": dict(AXRole="AXCheckBox", AXDescription="Mixer", AXValue=0),
            "transport": dict(AXRole="AXGroup"),
            "play": dict(AXRole="AXCheckBox", AXIdentifier="controlBar/playButton", AXValue=1),
            "position": dict(AXRole="AXGroup", AXDescription=L.label("playheadPositionGroupLabel")[1][0]),
            "bar": dict(AXRole="AXSlider", AXDescription=L.label("barSliderLabel")[1][0], AXValue=7)}
        self.it.get = lambda node, key: self.fields.get(node, {}).get(key)
        ax = self.it.ax = Mock()
        ax.children = lambda node: self.tree.get(node, [])
        ax.value = self.it.get
        ax.walk = lambda node, depth, level=0: L.AX.walk(ax, node, depth, level)

    def test_transport_and_lcd_in_separate_groups(self):
        self.assertTrue(self.it.button("Play"))
        self.assertEqual(self.it.read_bar(), 7)

    def test_ambiguous_control_logs_both_values(self):
        self.tree["views"].append("play")
        with self.assertRaises(ValueError):
            self.it.button("Play")
        self.assertEqual(len(self.it.note.call_args.kwargs["toolbar"]), 3)

    def test_duplicate_uses_the_editors_numeric_value(self):
        self.assertEqual(probe.OFFLINE["file.region_duplicate"],
                         [dict(field="region_duplicate", region="#1", value=53760)])

    def test_batches_cover_each_point_once(self):
        self.assertCountEqual([point for batch in probe.BATCHES.values() for point in batch],
                              list(probe.OFFLINE) + probe.POINTS)

    def test_timeout_resumes_only_proved_points_on_same_build(self):
        previous = dict(identity="one", passed=["file.output", "tracks.mute"])
        results = dict.fromkeys(["file.output", "tracks.mute", "tracks.arm", "plugins.set_bypass_verified"], "not run")
        probe.resume_passes(results, previous, "two")
        self.assertEqual(set(results.values()), {"not run"})
        probe.resume_passes(results, previous, "one")
        self.assertEqual(results, {"file.output": "", "tracks.mute": "", "tracks.arm": "not run",
                                   "plugins.set_bypass_verified": "not run"})

    def test_layout_difference_is_not_lost_to_diagnostic_truncation(self):
        expected = "count=4|0=4/1,1,1|1=4/1|12=4/1"
        observed = "count=4|0=4/1,1,1|1=4/1,0|12=4/1,1"
        reply = dict(expected=dict(send_layout=expected), rounds=[dict(readback=dict(send_layout=observed))])
        self.assertEqual(probe.layout_changes(reply), [("1=4/1", "1=4/1,0"), ("12=4/1", "12=4/1,1")])

    def test_queue_continuation_runs_interrupted_point_and_retries_failures(self):
        for exception in (probe.BudgetExpired, KeyboardInterrupt):
            with self.subTest(exception=exception):
                self.check_continuation(exception)

    def check_continuation(self, exception):
        with TemporaryDirectory() as tmp, patch.object(probe, "Background") as background, \
                patch.object(probe, "run_identity", return_value="same"), patch.object(probe, "tone"), \
                patch.object(probe.signal, "alarm"):
            root = Path(tmp)
            fixture = root / "fixture"
            fixture.mkdir()
            out = root / "run"
            args = Mock(binary="test", out=out, only=None, batch=None)
            host = background.return_value
            host.read_logic_running.return_value = False
            host.server = host.typist = None
            host.failure.return_value = "expired"
            points = ["file.output", "tracks.arm", "plugins.set_bypass_verified"]

            def interrupt(results):
                results["tracks.arm"] = "refused"
                host.point = "plugins.set_bypass_verified"
                raise exception()

            def finish(results):
                self.assertEqual(host.priority, {"plugins.set_bypass_verified"})
                self.assertEqual(results["file.output"], "")
                self.assertEqual(results["tracks.arm"], "not run")
                results.update({"tracks.arm": "refused", "plugins.set_bypass_verified": ""})

            host.offline.side_effect = lambda results: results.update({"file.output": ""})
            host.run_points.side_effect = interrupt
            with patch.object(probe, "FIXTURE", fixture):
                for attempt in range(2):
                    host.record = (root / "records").open("w")
                    host.open_copy.side_effect = lambda: (out / "records.jsonl").write_text("{}\n")
                    results = dict.fromkeys(points, "not run")
                    probe.run(args, results)
                    probe.shutil.rmtree(out)
                    host.run_points.side_effect = finish
            self.assertEqual(host.offline.call_count, 1)
            self.assertEqual(results["tracks.arm"], "refused")
            self.assertEqual(results["plugins.set_bypass_verified"], "")
            self.assertFalse((root / "run.resume.json").exists())
