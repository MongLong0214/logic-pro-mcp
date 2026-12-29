"""Offline counter-selection with the Mixer ordered differently from the rail."""
import unittest
from contextlib import nullcontext
from unittest.mock import Mock, patch

import probe_1586 as probe


class AssociationTests(unittest.TestCase):
    def replay(self, fault=None):
        it = Mock()
        it.mixer_for_read.side_effect = nullcontext
        it.window.return_value = "project"
        it.headers.return_value = ["header A", "header B"]
        it.read_tracks.return_value = ["A", "B"]
        it.project_mixers.return_value = ["mixer"]
        it.named_strips.return_value = [("B", "strip B"), ("A", "strip A")]
        it.strip.side_effect = lambda e: {"name": e[-1]}
        it.read_mutes.return_value = []
        selected = ["strip B"]
        it.get.side_effect = lambda e, key: selected if key == "AXSelectedChildren" else "mixer"
        it.read_tracks_selected.side_effect = lambda: ["AB".index(selected[0][-1])]

        def select(area, key, children):
            self.assertEqual((area, key), ("mixer", "AXSelectedChildren"))
            selected[:] = children
            return 0

        it.ax.set.side_effect = select
        reads = []

        def inspect(*args):
            name = selected[0][-1]
            reads.append(name)
            link = dict(track_index="AB".index(name), track_ref=name, mixer_strip_ref="m"+name,
                        source=sorted(probe.association_sources())[0])
            if name == "A" and fault:
                link.update(fault)
            return dict(sources=dict(tracks="ax_request_read", strips="ax_request_read"),
                        tracks=dict(rows=[dict(track_index=i, name=n, is_selected=n == name, track_ref=n)
                                          for i, n in enumerate("AB")]),
                        strips=dict(rows=[dict(strip_index=i, name=n, mixer_strip_ref="m"+n)
                                          for i, n in enumerate("BA")]),
                        associations=dict(rows=[link])), False

        it.call.side_effect = inspect
        results = probe.Results()
        with patch.object(probe.time, "sleep"):
            probe.associations(it, results)
        self.assertEqual(reads, ["B", "A"])
        self.assertEqual(selected, ["strip B"])
        return results

    def test_two_physical_pairs(self):
        results = self.replay()
        self.assertIn("inspect-session-association", results, results.failures)

    def test_bad_counter_pair_or_unknown_proof_fails_and_restores(self):
        for fault in (dict(source="unknown"), dict(track_ref="B"), dict(mixer_strip_ref="mB")):
            with self.subTest(fault=fault):
                self.assertIn("inspect-session-association", self.replay(fault).failures)
